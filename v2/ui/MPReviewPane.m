#import "MPReviewPane.h"

@implementation MPReviewPane {
    NSSegmentedControl *_filters;
    NSButton *_reload, *_action, *_reveal;
    NSSearchField *_search;
    NSScrollView *_list, *_detail;
    NSTableView *_table;
    NSTextView *_text;
    NSTextField *_notice;
    NSArray<NSDictionary *> *_rows, *_visible;
    NSArray<NSString *> *_modes;
    NSString *_lastFootprintPath;
    NSTimer *_footprintTimer;
    BOOL _filteringFromSearch;
    BOOL _busy;
}

- (void)dealloc {
    [_footprintTimer invalidate];
}

- (BOOL)isFlipped { return YES; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _reload = [NSButton buttonWithTitle:@"刷新" target:self action:@selector(refresh)];
        _action = [NSButton buttonWithTitle:@"审阅卸载…" target:self action:@selector(review)];
        _reveal = [NSButton buttonWithTitle:@"访达" target:self action:@selector(revealCurrent)];
        _reveal.hidden = YES;
        _search = [NSSearchField new];
        _search.placeholderString = @"筛选名称或路径";
        _search.target = self;
        _search.action = @selector(searchChanged);
        _search.sendsSearchStringImmediately = YES;
        _list = [NSScrollView new];
        _detail = [NSScrollView new];
        for (NSScrollView *v in @[_list,_detail]) {
            v.drawsBackground = NO;
            v.hasVerticalScroller = YES;
            v.autohidesScrollers = YES;
        }
        _table = [[NSTableView alloc] initWithFrame:NSMakeRect(0,0,240,200)];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"item"];
        column.resizingMask = NSTableColumnAutoresizingMask;
        [_table addTableColumn:column];
        _table.headerView = nil;
        _table.rowHeight = 29;
        _table.backgroundColor = NSColor.clearColor;
        _table.usesAlternatingRowBackgroundColors = YES;
        _table.delegate = self;
        _table.dataSource = self;
        _list.documentView = _table;
        _text = [[NSTextView alloc] initWithFrame:NSMakeRect(0,0,340,200)];
        _text.textContainer.widthTracksTextView = YES;
        _text.autoresizingMask = NSViewWidthSizable;
        _text.editable = NO;
        _text.font = [NSFont systemFontOfSize:13];
        _text.textContainerInset = NSMakeSize(12,10);
        _text.backgroundColor = [NSColor colorWithWhite:0 alpha:0.16];
        _detail.documentView = _text;
        _notice = [NSTextField wrappingLabelWithString:@""];
        _notice.font = [NSFont systemFontOfSize:11];
        _notice.textColor = NSColor.secondaryLabelColor;
        _notice.maximumNumberOfLines = 2;
        _notice.selectable = NO;
        for (NSView *v in @[_reload,_action,_reveal,_search,_list,_detail,_notice]) [self addSubview:v];
    }
    return self;
}
+ (BOOL)isTargetedMode:(NSString *)mode {
    return [@[@"render_intermediates",@"app_deep_caches",@"stale_installers"] containsObject:mode ?: @""];
}
+ (NSArray<NSString *> *)quittableHosts:(NSDictionary *)row mode:(NSString *)mode {
    NSArray *apps = row[@"blocked_apps"];
    BOOL targetedMatch = [self isTargetedMode:mode] && [row[@"kind"] isEqual:mode];
    BOOL planMatch = [mode isEqual:@"plans"] && [self isTargetedMode:row[@"kind"]] && [row[@"plan_id"] isKindOfClass:NSString.class];
    if ((!targetedMatch && !planMatch) || [row[@"eligible"] isEqual:@YES] ||
        ![row[@"path"] isKindOfClass:NSString.class] || ![apps isKindOfClass:NSArray.class]) return @[];
    for (id app in apps) if (![app isKindOfClass:NSString.class]) return @[];
    return apps;
}
- (void)showApplications:(BOOL)apps {
    _modes = apps ? @[@"apps",@"orphans",@"uninstalled"] : @[@"move",@"offloads",@"growth",@"duplicates",@"plans",
        @"render_intermediates",@"app_deep_caches",@"stale_installers",@"model_duplicates"];
    NSArray *names = apps ? @[@"应用足迹",@"孤儿候选",@"卸载台账"] :
                            @[@"可外移",@"回迁台账",@"暴涨目录",@"重复簇",@"外部提案",
                              @"渲染中间层",@"应用垃圾",@"旧安装包",@"模型副本"];
    [_filters removeFromSuperview];
    _filters = [NSSegmentedControl segmentedControlWithLabels:names trackingMode:NSSegmentSwitchTrackingSelectOne
                                                     target:self action:@selector(reload)];
    if (!apps) {  // Nine views still have to fit the narrowest window.
        _filters.controlSize = NSControlSizeSmall;
        _filters.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        _filters.segmentDistribution = NSSegmentDistributionFillProportionally;
    }
    [self addSubview:_filters];
    _filters.selectedSegment = 0;
    self.needsLayout = YES;
    [self reload];
}
- (void)layout {
    [super layout];
    CGFloat w=self.bounds.size.width, h=self.bounds.size.height, left=floor(w*0.35);
    _filters.frame=NSMakeRect(0,0,MIN(w-94,_modes.count>5 ? 700 : 475),30);
    _reload.frame=NSMakeRect(w-86,0,86,30);
    _search.frame=NSMakeRect(0,38,left,24);
    _list.frame=NSMakeRect(0,70,left,MAX(40,h-70));
    _table.tableColumns.firstObject.width = MAX(50,_list.contentSize.width);
    _detail.frame=NSMakeRect(left+12,38,w-left-12,MAX(40,h-78));
    _text.frameSize=NSMakeSize(_detail.contentSize.width,MAX(_text.frame.size.height,_detail.contentSize.height));
    _action.frame=NSMakeRect(w-166,h-33,166,31);
    _reveal.frame=NSMakeRect(_action.hidden ? w-66 : w-238,h-33,64,31);
    CGFloat rightReserve = (_action.hidden ? 0 : 176) + (_reveal.hidden ? 0 : 72);
    _notice.frame=NSMakeRect(left+14,h-34,MAX(60,w-left-24-rightReserve),30);
}
- (NSString *)mode {
    NSInteger i=_filters.selectedSegment;
    return i>=0 && i<(NSInteger)_modes.count ? _modes[(NSUInteger)i] : @"";
}
- (NSDictionary *)current {
    NSInteger i=_table.selectedRow;
    return i>=0 && i<(NSInteger)_visible.count ? _visible[(NSUInteger)i] : nil;
}
- (void)cancelPendingFootprint {
    [_footprintTimer invalidate];
    _footprintTimer = nil;
}
- (void)reload {
    [self cancelPendingFootprint];
    _lastFootprintPath = nil;
    _search.stringValue = @"";
    [self presentNotice:@""];
    [self presentRows:@[]];
    [self presentDetail:@"正在读取本机记录…"];
    if (_request) _request(self.mode,nil);
}
- (void)refresh {
    if ([self.mode isEqual:@"apps"]) {
        [self cancelPendingFootprint];
        _lastFootprintPath = nil;
        _search.stringValue = @"";
        [self presentNotice:@""];
        [self presentRows:@[]];
        [self presentDetail:@"正在更新应用图谱…"];
        if (_request) _request(@"refresh",nil);
    } else [self reload];
}
- (void)setBusy:(BOOL)busy {
    _busy = busy;
    _table.enabled = _search.enabled = _action.enabled = _reveal.enabled = _reload.enabled = _filters.enabled = !busy;
}
- (void)presentDetail:(NSString *)detail {
    _text.string = detail ?: @"";
    [_text scrollRangeToVisible:NSMakeRange(0,0)];
}
- (void)presentNotice:(NSString *)notice {
    _notice.stringValue = [notice isKindOfClass:NSString.class] ? notice : @"";
    _notice.toolTip = _notice.stringValue;
}
- (void)presentRows:(NSArray *)rows {
    _rows = rows;
    [self filter];
}
- (BOOL)selectPath:(NSString *)path {
    NSUInteger i = [_visible indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger n, BOOL *stop) {
        return [r[@"path"] isEqual:path];
    }];
    if (!path || i == NSNotFound) return NO;
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
    [_table scrollRowToVisible:(NSInteger)i];
    return YES;
}
- (void)searchChanged {
    _filteringFromSearch = YES;
    [self filter];
    _filteringFromSearch = NO;
}
- (void)filter {
    NSDictionary *prevRow = self.current;
    NSString *prevPath = [prevRow[@"path"] isKindOfClass:NSString.class] ? prevRow[@"path"] : nil;
    NSString *q = _search.stringValue;
    _visible = !q.length ? _rows : [_rows filteredArrayUsingPredicate:
        [NSPredicate predicateWithBlock:^BOOL(NSDictionary *r, NSDictionary *bindings) {
            return [r[@"title"] localizedCaseInsensitiveContainsString:q] ||
                   [r[@"detail"] localizedCaseInsensitiveContainsString:q];
        }]];
    [_table reloadData];
    if (_visible.count) {
        NSUInteger keepIdx = NSNotFound;
        if (prevPath.length) {
            keepIdx = [_visible indexOfObjectPassingTest:^BOOL(NSDictionary *r, NSUInteger n, BOOL *stop) {
                (void)n; (void)stop;
                return [r[@"path"] isEqual:prevPath];
            }];
        } else if (prevRow) {
            keepIdx = [_visible indexOfObjectIdenticalTo:prevRow];
        }
        NSUInteger target = (keepIdx != NSNotFound) ? keepIdx : 0;
        NSInteger before = _table.selectedRow;
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:target] byExtendingSelection:NO];
        if (before == (NSInteger)target) [self syncSelection];
    } else {
        [_table deselectAll:nil];
        [self cancelPendingFootprint];
        _lastFootprintPath = nil;
        _action.hidden = YES;
        _reveal.hidden = YES;
        [self presentDetail:[self.mode isEqual:@"growth"] ? @"暂无符合阈值的独立增长。至少需要两天的索引历史。" :
             [self.mode isEqual:@"move"] ? @"本次扫描没有可外移项。请先完成扫描并连接可用目标卷。" :
             [self.class isTargetedMode:self.mode] ? @"没有符合条件的项目。列表来自最近一次扫盘的索引。" : @"暂无匹配记录"];
    }
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _visible.count; }
- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)col row:(NSInteger)i {
    NSTableCellView *c = [table makeViewWithIdentifier:@"review" owner:self];
    if (!c) {
        c = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0,0,col.width,29)];
        c.identifier=@"review";
        NSTextField *label=[NSTextField labelWithString:@""];
        label.frame=NSMakeRect(7,6,col.width-14,17);
        label.autoresizingMask=NSViewWidthSizable;
        label.lineBreakMode=NSLineBreakByTruncatingMiddle;
        [c addSubview:label];
        c.textField=label;
    }
    NSDictionary *row=_visible[(NSUInteger)i];
    c.textField.attributedStringValue = [self.class titleForRow:row];
    c.toolTip = row[@"path"];
    return c;
}
/* The tag tells use apart at a glance. Unknown stays grey, it is not a finding. */
+ (NSAttributedString *)titleForRow:(NSDictionary *)row {
    NSMutableParagraphStyle *style = [NSMutableParagraphStyle new];
    style.lineBreakMode = NSLineBreakByTruncatingMiddle;
    NSDictionary *plain = @{NSFontAttributeName:[NSFont systemFontOfSize:NSFont.systemFontSize],
                            NSForegroundColorAttributeName:NSColor.labelColor, NSParagraphStyleAttributeName:style};
    NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
        initWithString:[row[@"title"] isKindOfClass:NSString.class] ? row[@"title"] : @"" attributes:plain];
    NSString *label = row[@"usage_label"];
    if (![label isKindOfClass:NSString.class] || !label.length) return text;
    NSColor *color = [row[@"usage"] isEqual:@"DORMANT"] ? NSColor.systemOrangeColor :
                     [row[@"usage"] isEqual:@"RECENT"] ? NSColor.systemGreenColor : NSColor.secondaryLabelColor;
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[@"   " stringByAppendingString:label]
        attributes:@{NSFontAttributeName:[NSFont systemFontOfSize:11 weight:NSFontWeightMedium],
                     NSForegroundColorAttributeName:color, NSParagraphStyleAttributeName:style}]];
    return text;
}
- (void)fireFootprintForRow:(NSDictionary *)row {
    if (!_request || _busy || ![self.mode isEqual:@"apps"]) return;
    if (row != self.current || [row[@"library"] isEqual:@YES]) return;
    NSString *path = [row[@"path"] isKindOfClass:NSString.class] ? row[@"path"] : nil;
    if (path.length && [path isEqual:_lastFootprintPath]) return;
    _lastFootprintPath = [path copy];
    _request(@"footprint", row);
}
- (void)syncSelection {
    [self cancelPendingFootprint];
    NSDictionary *row = self.current;
    NSString *mode = self.mode;
    _action.hidden = !row;
    NSString *rowPath = [row[@"path"] isKindOfClass:NSString.class] ? row[@"path"] : nil;
    _reveal.hidden = !(rowPath.length && rowPath.isAbsolutePath);
    if (!row) {
        _lastFootprintPath = nil;
        self.needsLayout = YES;
        return;
    }
    if ([mode isEqual:@"apps"]) {
        _action.title = @"审阅卸载计划…";
        _action.hidden = [row[@"system"] boolValue] || [row[@"managed"] boolValue];
        NSString *path = rowPath;
        BOOL samePath = path.length && [path isEqual:_lastFootprintPath];
        if (!samePath) [self presentDetail:row[@"detail"]];
        if (_request && !_busy && ![row[@"library"] isEqual:@YES] && !samePath) {
            if (_filteringFromSearch) {
                __weak typeof(self) weakSelf = self;
                _footprintTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:NO block:^(NSTimer *timer) {
                    MPReviewPane *s = weakSelf;
                    if (!s || s->_footprintTimer != timer) return;
                    s->_footprintTimer = nil;
                    [s fireFootprintForRow:row];
                }];
            } else {
                [self fireFootprintForRow:row];
            }
        }
    } else {
        _lastFootprintPath = nil;
        [self presentDetail:row[@"detail"]];
        if ([mode isEqual:@"move"]) {
            _action.title = @"确认外移…";
        } else {
            BOOL busy = [self.class quittableHosts:row mode:mode].count > 0;
            BOOL targetedPlan = [mode isEqual:@"plans"] && [self.class isTargetedMode:row[@"kind"]] && [row[@"plan_id"] isKindOfClass:NSString.class];
            _action.hidden = ![row[@"eligible"] boolValue] && !busy;
            _action.title = busy ? @"优雅退出并继续…" : [mode isEqual:@"offloads"] ? @"核验并回迁…" :
                ([self.class isTargetedMode:mode] || targetedPlan) ? @"移入废纸篓…" : @"还原应用…";
        }
    }
    self.needsLayout = YES;
}
- (void)tableViewSelectionDidChange:(NSNotification *)note {
    (void)note;
    [self syncSelection];
}
- (void)revealCurrent {
    NSString *path = [self.current[@"path"] isKindOfClass:NSString.class] ? self.current[@"path"] : nil;
    if (path.length && path.isAbsolutePath) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[[NSURL fileURLWithPath:path]]];
    }
}
- (void)review {
    if (_request && self.current && !_busy && !_action.hidden) _request(@"review",self.current);
}
@end
