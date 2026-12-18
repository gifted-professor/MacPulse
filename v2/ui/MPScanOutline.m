#import "MPScanOutline.h"
#import "MPScanSnapshot.h"

@implementation MPDirNode
@end

static const CGFloat MPOutlineLineHeight = 17;

// Optional annotations may be absent on older snapshots, or null in partial reviews.
static NSDictionary *MPOutlineDictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSString *MPOutlineText(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSString *text = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length ? text : nil;
}

static NSString *MPOutlinePath(NSDictionary *row) {
    NSString *path = MPOutlineDictionary(row)[@"path"];
    return [path isKindOfClass:NSString.class] && path.isAbsolutePath ? path : nil;
}

static BOOL MPOutlinePackage(NSDictionary *row) {
    id package = row[@"is_package"];
    return (package && ![package isEqual:@NO]) || MPScanPackagePath(MPOutlinePath(row));
}

static NSNumber *MPOutlineBytes(id value) {
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)value) || [value longLongValue] < 0) return nil;
    return value;
}

static NSDictionary *MPOutlineMetrics(NSDictionary *row, NSDictionary *review) {
    return MPOutlineDictionary(row[@"space_metrics"]) ?: MPOutlineDictionary(review[@"space_metrics"]);
}

static NSString *MPOutlineSpace(NSDictionary *metrics) {
    NSString *summary = MPOutlineText(metrics[@"summary_text"]);
    if (summary) return summary;
    // An unknown immediate release is not zero. Never infer it from allocated bytes.
    NSNumber *bytes = MPOutlineBytes(metrics[@"immediate_reclaim_bytes"]);
    if (!bytes) return nil;
    NSString *size = bytes.longLongValue ? [NSByteCountFormatter stringFromByteCount:bytes.longLongValue
        countStyle:NSByteCountFormatterCountStyleFile] : @"0 B";
    NSString *note = MPOutlineText(metrics[@"immediate_reclaim_note"]);
    return [NSString stringWithFormat:@"可立即释放 %@%@%@", size, note ? @"，" : @"", note ?: @""];
}

static NSString *MPOutlineEvidence(id entries, NSString *label) {
    if (![entries isKindOfClass:NSArray.class]) return nil;
    NSMutableArray *parts = nil;
    for (id entry in entries) {
        NSString *text = MPOutlineText(MPOutlineDictionary(entry)[@"summary"] ?: entry);
        if (!text) continue;
        // Row measurement needs only the first valid entry, even on a large index.
        if (!label) return text;
        if (!parts) parts = [NSMutableArray array];
        [parts addObject:text];
    }
    return parts.count ? [NSString stringWithFormat:@"%@ · %@", label, [parts componentsJoinedByString:@" / "]] : nil;
}

@interface MPOutlineCell : NSTableCellView
@property(nonatomic,strong) NSButton *check, *reveal, *protect, *memory, *drill, *action;
@property(nonatomic) BOOL folder;
@property(nonatomic,strong) NSTextField *detail, *size, *metrics, *evidence, *counterEvidence;
@property(nonatomic,copy) void (^click)(NSButton *);
@end

@implementation MPOutlineCell
- (BOOL)isFlipped { return YES; }
- (NSButton *)button:(NSString *)name {
    NSButton *b = [NSButton buttonWithTitle:name target:self action:@selector(performClick:)];
    b.bezelStyle = NSBezelStyleRoundRect;
    b.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    [self addSubview:b];
    return b;
}
- (void)performClick:(NSButton *)sender { if (_click) _click(sender); }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _check = [NSButton checkboxWithTitle:@"" target:self action:@selector(performClick:)];
        [self addSubview:_check];
        _reveal = [self button:@"访达"];
        _protect = [self button:@"🔒"];
        _memory = [self button:@"标记 ▾"];
        _memory.toolTip = @"记录使用偏好（⌃↩），不会移动或删除文件，也不会解除保护";
        _drill = [self button:@"深入扫描"];
        _action = [self button:@""];
        NSTextField *name = [NSTextField labelWithString:@""];
        name.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        [self addSubview:name];
        self.textField = name;
        _detail = [NSTextField labelWithString:@""];
        _metrics = [NSTextField labelWithString:@""];
        _evidence = [NSTextField labelWithString:@""];
        _counterEvidence = [NSTextField labelWithString:@""];
        for (NSTextField *line in @[_detail, _metrics, _evidence, _counterEvidence]) {
            line.font = [NSFont systemFontOfSize:11];
            line.lineBreakMode = NSLineBreakByTruncatingTail;
            [self addSubview:line];
        }
        _size = [NSTextField labelWithString:@""];
        _size.alignment = NSTextAlignmentRight;
        _size.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        [self addSubview:_size];
        name.lineBreakMode = _size.lineBreakMode = NSLineBreakByTruncatingMiddle;
    }
    return self;
}
- (void)layout {
    [super layout];
    CGFloat w = self.bounds.size.width, left = _check.hidden ? 5 : 24;
    _check.frame = NSMakeRect(1,4,20,20);
    // The name matters more than the caption in a narrow window.
    BOOL roomy = w >= 860;
    _protect.title = !roomy ? @"🔒" : _folder ? @"🔒 保护此目录" : @"🔒 保护此文件";
    _drill.title = w < 540 ? @"深入" : @"深入扫描";
    for (NSButton *b in @[_reveal,_protect,_memory,_drill,_action]) {
        if (b.hidden) continue;
        CGFloat width = MAX(40, ceil(b.intrinsicContentSize.width));
        w -= width + 5;
        b.frame = NSMakeRect(w,2,width,24);
    }
    CGFloat sizeWidth = MIN(92, MAX(0, w-left-70));
    _size.frame = NSMakeRect(MAX(left,w-sizeWidth-8),6,sizeWidth,17);
    self.textField.frame = NSMakeRect(left,5,MAX(0,NSMinX(_size.frame)-left-4),18);

    // The annotations can use the full width below the buttons. Keep counter-evidence
    // in a separate field so a long list of supporting evidence cannot push it out.
    CGFloat width = MAX(0, NSWidth(self.bounds)-left-6);
    _detail.frame = NSMakeRect(left,27,width,16);
    CGFloat y = 27 + MPOutlineLineHeight;
    if (!_metrics.hidden) {
        _metrics.frame = NSMakeRect(left,y,width,16);
        y += MPOutlineLineHeight;
    }
    if (!_evidence.hidden && !_counterEvidence.hidden) {
        CGFloat half = MAX(0, floor((width-12)/2));
        _evidence.frame = NSMakeRect(left,y,half,16);
        _counterEvidence.frame = NSMakeRect(left+half+12,y,half,16);
    } else {
        _evidence.frame = _counterEvidence.frame = NSMakeRect(left,y,width,16);
    }
}
@end

/* Same rule as the window around it, see MPDiskScanWindowController.m. */
static BOOL MPOutlineSolid(void) {
    return NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency ||
           [[NSUserDefaults.standardUserDefaults stringForKey:@"glassTheme"] isEqual:@"high_contrast"];
}

@implementation MPScanOutline {
    MPDirNode *_rootNode;
    NSMutableDictionary<NSNumber *,MPDirNode *> *_pool;
    NSUInteger _epoch;
    NSInteger _generation;
    BOOL _indexed, _solid;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"storage"];
        col.minWidth = 520;
        col.resizingMask = NSTableColumnAutoresizingMask;
        [self addTableColumn:col];
        self.outlineTableColumn = col;
        self.headerView = nil;
        self.backgroundColor = NSColor.clearColor;
        self.rowHeight = 48;
        self.indentationPerLevel = 14;
        self.usesAlternatingRowBackgroundColors = YES;
        self.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
        self.dataSource = self;
        self.delegate = self;
        self.gridColor = [NSColor colorWithWhite:1 alpha:0.45];
        [self refreshContrast];
    }
    return self;
}

- (void)refreshContrast {
    BOOL solid = MPOutlineSolid();
    if (solid == _solid) return;
    _solid = solid;
    self.gridStyleMask = _solid ? NSTableViewSolidHorizontalGridLineMask : NSTableViewGridNone;
}

- (void)resetIndexed:(BOOL)indexed {
    ++_epoch;
    _generation = 0;
    _indexed = indexed;
    _pool = [NSMutableDictionary dictionary];
    _rootNode = [MPDirNode new];
    [self reloadData];
}

- (MPDirNode *)nodeFor:(NSDictionary *)row parent:(MPDirNode *)parent {
    NSNumber *key = row[@"dir_id"];
    BOOL directory = _indexed && [key isKindOfClass:NSNumber.class] && [row[@"is_dir"] isEqual:@YES];
    MPDirNode *node = directory ? _pool[key] : nil;
    if (!node) {
        node = [MPDirNode new];
        if (directory) _pool[key] = node;
    }
    node.item = row;
    node.locked = parent.locked || MPOutlinePackage(row);
    node.parent = parent;
    return node;
}

- (void)showSnapshot:(NSArray<NSDictionary *> *)rows filter:(NSString *)tier {
    [self resetIndexed:NO];
    if (![rows isKindOfClass:NSArray.class]) return;
    NSMutableArray *roots = [NSMutableArray array];
    BOOL (^matchesTier)(NSDictionary *) = ^BOOL(NSDictionary *r) {
        return [r[@"tier"] isEqual:tier] || ([tier isEqual:@"safe"] && [r[@"user_reviewed_trashable"] isEqual:@YES]);
    };
    for (NSDictionary *item in rows) {
        if (!MPOutlineDictionary(item)) continue;
        NSArray *subs = [item[@"sub_items"] isKindOfClass:NSArray.class] ? item[@"sub_items"] : @[];
        BOOL match = [tier isEqual:@"all"] || matchesTier(item);
        if (!match) for (NSDictionary *sub in subs) if (matchesTier(MPOutlineDictionary(sub))) { match=YES; break; }
        if (!match) continue;
        MPDirNode *n = [self nodeFor:item parent:_rootNode];
        NSMutableArray *children = [NSMutableArray array];
        for (NSDictionary *row in subs) if (MPOutlineDictionary(row)) [children addObject:[self nodeFor:row parent:n]];
        n.children = children;
        n.loaded = YES;
        [roots addObject:n];
    }
    _rootNode.children = roots;
    [self reloadData];
    /* What matches may be inside. A parent listed only for that would look like a wrong match while closed. */
    if ([tier isEqual:@"all"]) return;
    for (MPDirNode *n in roots)
        for (MPDirNode *sub in n.children) if (matchesTier(sub.item)) { [self expandItem:n]; break; }
}

- (void)showIndex:(NSString *)path {
    [self resetIndexed:YES];
    _rootNode.item = @{@"path":path,@"is_dir":@YES};
    _rootNode.locked = MPScanPackagePath(path);
    [self fetchNode:_rootNode];
}

- (void)installPage:(NSDictionary *)page parent:(MPDirNode *)parent {
    NSMutableArray *children = [parent.children mutableCopy] ?: [NSMutableArray array];
    if ([children.lastObject more]) [children removeLastObject];
    for (NSDictionary *row in page[@"rows"]) {
        MPDirNode *node = [self nodeFor:row parent:parent];
        if (row[@"page"] && !node.loaded) [self installPage:row[@"page"] parent:node];
        [children addObject:node];
    }
    parent.offset = [page[@"next"] integerValue];
    if (parent.offset) {
        MPDirNode *more = [MPDirNode new];
        more.more = YES;
        more.parent = parent;
        [children addObject:more];
    }
    parent.loaded = YES;
    parent.children = children;
}

- (void)fetchNode:(MPDirNode *)node {
    if (!_fetch || node.loading || !_indexed || (node.loaded && !node.offset)) return;
    node.loading = YES;
    NSUInteger epoch = _epoch;
    __weak typeof(self) weakSelf = self;
    _fetch(node.item[@"path"], node.offset, _generation, ^(NSDictionary *page, NSString *error) {
        MPScanOutline *s = weakSelf;
        if (!s || epoch != s->_epoch) return;
        node.loading = NO;
        if (error || ![page[@"rows"] isKindOfClass:NSArray.class] ||
            (s->_generation && s->_generation != [page[@"generation"] integerValue]) ||
            (node.item[@"dir_id"] && ![node.item[@"dir_id"] isEqual:page[@"parent_id"]])) {
            /* Closed again, so that opening it asks once more. Pages already read stay. */
            if (node != s->_rootNode && !node.loaded) [s collapseItem:node];
            if (s.notice) s.notice(error ?: @"索引已变化，请刷新索引");
            return;
        }
        s->_generation = [page[@"generation"] integerValue];
        [s installPage:page parent:node];
        if (node == s->_rootNode) [s reloadData];
        else [s reloadItem:node reloadChildren:YES];
        if (!node.children.count && s.notice) s.notice(@"没有已收录的子项");
    });
}

- (NSInteger)outlineView:(NSOutlineView *)view numberOfChildrenOfItem:(MPDirNode *)n {
    return (NSInteger)(n ?: _rootNode).children.count;
}
- (id)outlineView:(NSOutlineView *)view child:(NSInteger)i ofItem:(MPDirNode *)n {
    return (n ?: _rootNode).children[(NSUInteger)i];
}
- (BOOL)outlineView:(NSOutlineView *)view isItemExpandable:(MPDirNode *)n {
    return n.children.count || (_indexed && !n.loaded && [n.item[@"is_dir"] isEqual:@YES]);
}
- (void)outlineViewItemDidExpand:(NSNotification *)note {
    MPDirNode *n = note.userInfo[@"NSObject"];
    if (n && !n.loaded) [self fetchNode:n];
}

- (CGFloat)outlineView:(NSOutlineView *)view heightOfRowByItem:(MPDirNode *)node {
    NSDictionary *review = MPOutlineDictionary(node.item[@"context_review"]);
    NSDictionary *metrics = MPOutlineMetrics(node.item, review);
    // AppKit measures offscreen rows too. Defer formatting byte counts and joining
    // summaries until a reusable cell is actually requested.
    BOOL space = MPOutlineText(metrics[@"summary_text"]) || MPOutlineBytes(metrics[@"immediate_reclaim_bytes"]);
    BOOL evidence = MPOutlineEvidence(review[@"evidence_summaries"], nil) ||
                    MPOutlineEvidence(review[@"counter_evidence_summaries"], nil);
    return self.rowHeight + MPOutlineLineHeight * (evidence + space);
}

// Preference verbs have their own allow-list. Do not forward a disk action through a menu item.
- (void)chooseMemory:(NSMenuItem *)sender {
    NSString *verb = sender.identifier;
    NSDictionary *row = sender.representedObject;
    if (!_act || (NSUInteger)sender.tag != _epoch || !MPOutlinePath(row) || MPOutlinePackage(row)) return;
    if ([verb isEqual:@"keep_long_term"] || [verb isEqual:@"plan_archive"] || [verb isEqual:@"confirmed_obsolete"])
        _act(verb, row);
}

- (NSMenu *)memoryMenuForItem:(NSDictionary *)item {
    if (!MPOutlinePath(item) || MPOutlinePackage(item)) return nil;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"记录使用偏好"];
    for (NSArray *choice in @[@[@"📌 记住：长期有用", @"keep_long_term"],
                              @[@"📦 标记：已完结待归档", @"plan_archive"],
                              @[@"🗑 标记：确认已废弃", @"confirmed_obsolete"]]) {
        NSMenuItem *entry = [menu addItemWithTitle:choice[0] action:@selector(chooseMemory:) keyEquivalent:@""];
        entry.identifier = choice[1];
        entry.representedObject = item;
        entry.tag = (NSInteger)_epoch; // A new snapshot may arrive while AppKit tracks the menu.
        entry.target = self;
        entry.toolTip = @"只记录使用偏好，不移动或删除文件，不解除保护";
    }
    return menu;
}

- (NSMenu *)memoryMenuAtRow:(NSInteger)row {
    MPDirNode *node = row < 0 ? nil : [self itemAtRow:row];
    return !node || node.locked || node.more ? nil : [self memoryMenuForItem:node.item];
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSInteger row = [self rowAtPoint:[self convertPoint:event.locationInWindow fromView:nil]];
    return [self memoryMenuAtRow:row];
}

- (BOOL)accessibilityPerformShowMenu {
    NSInteger row = self.selectedRow;
    NSMenu *menu = [self memoryMenuAtRow:row];
    if (!menu || !self.window) return NO;
    [self scrollRowToVisible:row];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(20, NSMidY([self rectOfRow:row])) inView:self];
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    if ((event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask) == NSEventModifierFlagControl &&
        [event.charactersIgnoringModifiers isEqual:@"\r"] && [self accessibilityPerformShowMenu]) return;
    [super keyDown:event];
}

- (void)configure:(MPOutlineCell *)cell node:(MPDirNode *)node {
    NSDictionary *row = node.item;
    NSString *path = MPOutlinePath(row);
    NSDictionary *known = path && !node.more && !node.locked && _state ? MPOutlineDictionary(_state(row)) : nil;
    BOOL kept = [known[@"protected"] isEqual:@YES];
    NSDictionary *state = !_indexed || kept ? known : nil;
    NSString *action = _indexed || kept ? nil : state[@"action"];
    if (![action isEqual:@"trash"] && ![action isEqual:@"move_external"] && ![action isEqual:@"quit_trash"]) action = nil;
    cell.action.hidden = !action;
    cell.action.title = [action isEqual:@"trash"] ? @"废纸篓…" : [action isEqual:@"quit_trash"] ? @"退应用清理…" : @"外移…";
    cell.check.hidden = ![action isEqual:@"trash"];
    cell.check.state = [state[@"checked"] isEqual:@YES] ? NSControlStateValueOn : NSControlStateValueOff;
    cell.drill.hidden = !path || ![row[@"is_dir"] isEqual:@YES] || node.locked;
    cell.reveal.hidden = node.more || !path;
    cell.folder = [row[@"is_dir"] isEqual:@YES];
    cell.memory.hidden = node.more || node.locked || !path;
    cell.protect.hidden = cell.memory.hidden || kept;
    cell.protect.toolTip = cell.folder ? @"🔒 保护此目录，不再允许清理或外移" : @"🔒 保护此文件，不再允许清理或外移";
    if (node.more) { cell.action.hidden = NO; cell.action.title = @"加载更多"; }
    NSString *name = MPOutlineText(row[@"display_name"]) ?: path.lastPathComponent ?: @"未命名";
    /* The box has no title and the lock may be a bare symbol. Every row has the same buttons, so each is told apart by name. */
    cell.check.accessibilityLabel = [NSString stringWithFormat:@"选择 %@", name];
    cell.protect.accessibilityLabel = [NSString stringWithFormat:@"保护此%@ %@", cell.folder ? @"目录" : @"文件", name];
    cell.memory.accessibilityLabel = [NSString stringWithFormat:@"记录使用偏好 %@", name];
    cell.memory.accessibilityHelp = cell.memory.toolTip;
    cell.drill.accessibilityLabel = [NSString stringWithFormat:@"深入扫描 %@", name];
    cell.reveal.accessibilityLabel = [NSString stringWithFormat:@"在访达中显示 %@", name];
    cell.action.accessibilityLabel = node.more ? @"加载更多" : [NSString stringWithFormat:@"%@ %@", cell.action.title, name];
    NSString *tag = node.locked ? @"🔒 封装包" : MPOutlineText(state[@"tag"]) ?: @"索引 · 只读";
    cell.textField.stringValue = node.more ? @"其余子项" : [NSString stringWithFormat:@"%@    ·    %@",name,tag];
    cell.textField.textColor = node.locked && !_solid ? NSColor.systemOrangeColor : NSColor.labelColor;
    NSDictionary *review = MPOutlineDictionary(row[@"context_review"]);
    NSString *badge = MPOutlineText(review[@"badge"]) ?: MPOutlineText(row[@"offline_badge"]);
    NSString *prose = MPOutlineText(review[@"prose"]) ?: MPOutlineText(row[@"offline_insight"]);
    NSString *what = MPOutlineText(row[@"what_is_it"]), *why = MPOutlineText(row[@"why_safe_or_not"]);
    NSString *detail = prose ?: why ?: what ?: @"";
    if (badge) detail = [NSString stringWithFormat:@"【%@】 %@", badge, detail.length ? detail : path ?: @""];
    else if (!prose && path) detail = detail.length ? [NSString stringWithFormat:@"%@   %@",path,detail] : path;
    cell.detail.stringValue = detail;
    cell.detail.lineBreakMode = badge || prose ? NSLineBreakByTruncatingTail : NSLineBreakByTruncatingMiddle;
    cell.metrics.stringValue = MPOutlineSpace(MPOutlineMetrics(row, review)) ?: @"";
    cell.evidence.stringValue = MPOutlineEvidence(review[@"evidence_summaries"], @"证据") ?: @"";
    cell.counterEvidence.stringValue = MPOutlineEvidence(review[@"counter_evidence_summaries"], @"反证") ?: @"";
    for (NSTextField *field in @[cell.detail, cell.metrics, cell.evidence, cell.counterEvidence]) {
        field.hidden = !field.stringValue.length;
        field.textColor = _solid || field == cell.counterEvidence ? NSColor.labelColor : NSColor.secondaryLabelColor;
    }
    NSMutableArray *lines = [NSMutableArray array];
    for (NSString *line in @[path ?: @"", badge ?: @"", prose ?: @"", cell.metrics.stringValue,
                             cell.evidence.stringValue, cell.counterEvidence.stringValue, what ?: @"", why ?: @""])
        if (line.length && ![lines containsObject:line]) [lines addObject:line];
    cell.toolTip = node.more ? nil : [lines componentsJoinedByString:@"\n"];
    cell.accessibilityHelp = cell.toolTip;
    cell.textField.accessibilityHelp = cell.toolTip;
    NSNumber *bytes = MPOutlineBytes(row[@"physical_bytes"]);
    cell.size.stringValue = !bytes ? @"" : [NSByteCountFormatter stringFromByteCount:bytes.longLongValue
        countStyle:NSByteCountFormatterCountStyleFile];
    __weak typeof(self) weakSelf = self;
    __weak MPOutlineCell *weakCell = cell;
    cell.click = ^(NSButton *b) {
        MPScanOutline *s = weakSelf;
        MPOutlineCell *c = weakCell;
        if (!s || !c || !s.act || b.hidden) return;
        if (node.more) { [s fetchNode:node.parent]; return; }
        if (b == c.memory) {
            if (!node.locked) [[s memoryMenuForItem:row] popUpMenuPositioningItem:nil
                atLocation:NSMakePoint(NSMinX(b.frame), NSMaxY(b.frame)+2) inView:c];
            return;
        }
        NSString *verb = b == c.check ? @"toggle" : b == c.reveal ? @"reveal" : b == c.drill ? @"drill" :
                         b == c.protect ? @"protect" : action;
        if (node.locked && ![verb isEqual:@"reveal"]) return;
        s.act(verb,row);
    };
    cell.needsLayout = YES;
}
- (NSView *)outlineView:(NSOutlineView *)view viewForTableColumn:(NSTableColumn *)column item:(MPDirNode *)node {
    MPOutlineCell *c = [self makeViewWithIdentifier:@"storageCell" owner:self];
    if (!c) {
        _allocatedCells++;
        c = [[MPOutlineCell alloc] initWithFrame:NSMakeRect(0,0,column.width,[self outlineView:view heightOfRowByItem:node])];
        c.identifier = @"storageCell";
    }
    [self configure:c node:node];
    return c;
}
- (void)syncVisible {
    [self refreshContrast];
    NSRange range = [self rowsInRect:self.visibleRect];
    for (NSUInteger i = range.location; i < NSMaxRange(range); i++) {
        MPOutlineCell *cell = [self viewAtColumn:0 row:(NSInteger)i makeIfNecessary:NO];
        if (cell) [self configure:cell node:[self itemAtRow:(NSInteger)i]];
    }
}
@end
