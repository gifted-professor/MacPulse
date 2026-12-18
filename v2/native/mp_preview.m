/*
 * Isolated, one-image preview for SessionMesh. stdin -> stdout only.
 * No source/destination paths, user-supplied filters or external processes.
 * Usage: mp_preview cpu|gpu < image.png > preview.jpg
 */
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#include <sysexits.h>
#include <unistd.h>
#include <zlib.h>

enum { MAX_BYTES = 2 * 1024 * 1024, MAX_EDGE = 8192, MAX_PIXELS = 16 * 1024 * 1024, SIZE = 1024 };

static BOOL withinLimits(size_t w, size_t h) {
    return w && h && w <= MAX_EDGE && h <= MAX_EDGE && w * h <= MAX_PIXELS;
}

static uint32_t read32(const uint8_t *p) {
    uint32_t n;
    memcpy(&n, p, sizeof(n));
    return CFSwapInt32BigToHost(n);
}

/* Require exactly one bounded stream of scanlines. Do not inflate comments,
 * embedded profiles or other compressed ancillary payloads, even via ImageIO. */
static BOOL validStream(NSData *payload, size_t expected) {
    z_stream stream = {0};
    stream.next_in = (Bytef *)payload.bytes;
    stream.avail_in = (uInt)payload.length;
    if (inflateInit(&stream) != Z_OK) return NO;
    uint8_t buf[16384];
    int status;
    do {
        stream.next_out = buf;
        stream.avail_out = sizeof(buf);
        status = inflate(&stream, Z_NO_FLUSH);
    } while (status == Z_OK && stream.total_out <= expected);
    BOOL valid = status == Z_STREAM_END && !stream.avail_in && stream.total_out == expected;
    inflateEnd(&stream);
    return valid;
}

/* Single, non-interlaced PNG. Remove compressed metadata before decoding. */
static NSData *checkedPNG(NSData *src) {
    const uint8_t *p = src.bytes;
    size_t n = src.length;
    if (n < 33 || memcmp(p, "\x89PNG\r\n\x1a\n", 8)) return nil;
    NSMutableData *safe = [NSMutableData dataWithBytes:p length:8];
    NSMutableData *payload = [NSMutableData data];
    size_t expected = 0, chunks = 0;
    for (size_t i = 8; i + 12 <= n && ++chunks <= 4096;) {
        size_t len = read32(p + i);
        const uint8_t *tag = p + i + 4, *data = tag + 4;
        if (len > n - i - 12 || crc32(0, tag, (uInt)len + 4) != read32(data + len)) return nil;
        if (i == 8) {
            if (memcmp(tag, "IHDR", 4) || len != 13 || data[10] || data[11] || data[12]) return nil;
            size_t w = read32(data), h = read32(data + 4);
            unsigned bits = data[8], type = data[9];
            static const unsigned channels[] = {1, 0, 3, 1, 2, 0, 4};
            if (!withinLimits(w, h) || type > 6 || !channels[type] ||
                !bits || bits > 16 || (bits & (bits - 1)) || (type == 3 && bits > 8) ||
                (bits < 8 && type != 0 && type != 3)) return nil;
            expected = ((w * channels[type] * bits + 7) / 8 + 1) * h;
            if (expected > 68 * 1024 * 1024) return nil;
        } else if (!memcmp(tag, "IDAT", 4)) {
            [payload appendBytes:data length:len];
        } else if (!memcmp(tag, "IEND", 4)) {
            if (len || i + 12 != n || !validStream(payload, expected)) return nil;
            [safe appendBytes:p + i length:12];
            return safe;
        } else if (!memcmp(tag, "PLTE", 4) || !memcmp(tag, "tRNS", 4)) {
            if (len > 768) return nil;
        } else if (!memcmp(tag, "eXIf", 4)) {
            if (len > 65536) return nil;
        } else {
            if (!(tag[0] & 0x20) || !memcmp(tag, "acTL", 4) ||
                !memcmp(tag, "fcTL", 4) || !memcmp(tag, "fdAT", 4)) return nil;
            i += 12 + len;
            continue;
        }
        [safe appendBytes:p + i length:len + 12];
        i += 12 + len;
    }
    return nil;
}

/* Walk segment lengths, including progressive scans. Bound the actual SOF,
 * reject auxiliary frames, deferred heights, MPF and data after EOI. */
static BOOL checkedJPEG(NSData *src, NSMutableData *clean) {
    const uint8_t *p = src.bytes;
    size_t n = src.length;
    if (n < 4 || p[0] != 0xff || p[1] != 0xd8) return NO;
    BOOL frame = NO, entropy = NO;
    unsigned scans = 0, segments = 0;
    size_t keep = 0;
    for (size_t i = 2; i < n;) {
        if (p[i++] != 0xff) {
            if (!entropy) return NO;
            continue;
        }
        size_t marker = i-1;
        while (i < n && p[i] == 0xff) i++;
        if (i == n) return NO;
        uint8_t tag = p[i++];
        if (entropy && (!tag || (tag >= 0xd0 && tag <= 0xd7))) continue;
        entropy = NO;
        if (tag == 0xd9) {
            if (!scans || i != n) return NO;
            if (clean) [clean appendBytes:p + keep length:n - keep];
            return YES;
        }
        if (i + 2 > n || ++segments > 4096) return NO;
        size_t len = (p[i] << 8) | p[i+1];
        if (len < 2 || len > n - i) return NO;
        if (tag == 0xc0 || tag == 0xc2) {
            if (frame || len < 11 || p[i+2] != 8 ||
                !withinLimits((p[i+5] << 8) | p[i+6], (p[i+3] << 8) | p[i+4])) return NO;
            frame = YES;
        } else if (tag == 0xda) {
            if (!frame || ++scans > 32) return NO;
            entropy = YES;
        } else if (tag >= 0xe0 && tag <= 0xef) {
            if (tag == 0xe2 && len >= 6 && !memcmp(p+i+2, "MPF\0", 4)) return NO;
        } else if (tag != 0xc4 && tag != 0xdb && tag != 0xdd && tag != 0xfe) return NO;
        /* ImageIO may add anonymous EXIF and Photoshop tags even to a new
         * bitmap. Keep only JFIF and coding segments in the sRGB output. */
        if (clean && ((tag > 0xe0 && tag <= 0xef) || tag == 0xfe)) {
            [clean appendBytes:p + keep length:marker - keep];
            keep = i + len;
        }
        i += len;
    }
    return NO;
}

static CGImageRef decode(NSData *data, unsigned size) CF_RETURNS_RETAINED {
    BOOL jpeg = checkedJPEG(data, nil);
    if (!jpeg && !(data = checkedPNG(data))) return NULL;
    CFStringRef type = jpeg ? CFSTR("public.jpeg") : CFSTR("public.png");
    if (@available(macOS 14.2, *)) {
        if (CGImageSourceSetAllowableTypes((__bridge CFArrayRef)@[(__bridge NSString *)type])) return NULL;
    }
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!src) return NULL;
    CGImageRef image = NULL;
    if (CGImageSourceGetType(src) && CFEqual(CGImageSourceGetType(src), type) &&
        CGImageSourceGetCount(src) == 1 && CGImageSourceGetStatus(src) == kCGImageStatusComplete) {
        NSDictionary *opts = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(size)
        };
        image = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
        if (image && (CGImageSourceGetStatusAtIndex(src, 0) != kCGImageStatusComplete ||
                      CGImageGetWidth(image) > size || CGImageGetHeight(image) > size)) {
            CGImageRelease(image);
            image = NULL;
        }
    }
    CFRelease(src);
    return image;
}

/* Explicit Metal-only destination. Read back the completed texture rather than
 * silently falling back to a CPU renderer when the device is unavailable. */
static int renderGPU(CGImageRef image, CGContextRef bitmap, size_t w, size_t h) {
    id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
    if (!gpu) return EX_UNAVAILABLE;
    id<MTLCommandQueue> queue = [gpu newCommandQueue];
    if (!queue) return EX_UNAVAILABLE;
    CIContext *ctx = [CIContext contextWithMTLCommandQueue:queue options:@{kCIContextCacheIntermediates:@NO}];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id<MTLTexture> texture = [gpu newTextureWithDescriptor:desc];
    if (!ctx || !texture) return EX_SOFTWARE;
    CIRenderDestination *dst = [[CIRenderDestination alloc] initWithMTLTexture:texture commandBuffer:nil];
    dst.flipped = YES;
    dst.colorSpace = CGBitmapContextGetColorSpace(bitmap);
    CIImage *input = [CIImage imageWithCGImage:image];
    CGAffineTransform scale = CGAffineTransformMakeScale(w / input.extent.size.width, h / input.extent.size.height);
    CIImage *resized = [input.imageByClampingToExtent imageByApplyingTransform:scale highQualityDownsample:YES];
    CIImage *flat = [resized imageByCompositingOverImage:[CIImage imageWithColor:CIColor.whiteColor]];
    CIRenderTask *render = [ctx startTaskToRender:flat fromRect:CGRectMake(0,0,w,h)
                                    toDestination:dst atPoint:CGPointZero error:NULL];
    if (![render waitUntilCompletedAndReturnError:NULL]) return EX_SOFTWARE;
    size_t stride = CGBitmapContextGetBytesPerRow(bitmap);
    id<MTLBuffer> result = [gpu newBufferWithLength:stride*h options:MTLResourceStorageModeShared];
    /* Releasing an encoder without endEncoding aborts. Open it last. */
    if (!result) return EX_SOFTWARE;
    id<MTLCommandBuffer> cmd = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    if (!blit) return EX_SOFTWARE;
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
               sourceSize:MTLSizeMake(w,h,1) toBuffer:result destinationOffset:0
   destinationBytesPerRow:stride destinationBytesPerImage:stride*h];
    [blit endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) return EX_SOFTWARE;
    memcpy(CGBitmapContextGetData(bitmap), result.contents, stride*h);
    return EX_OK;
}

static int preview(CGImageRef source, BOOL gpu) {
    size_t width = CGImageGetWidth(source), height = CGImageGetHeight(source);
    if (!withinLimits(width, height)) return EX_DATAERR;
    double scale = MIN(1.0, (double)SIZE / MAX(width,height));
    size_t w = MAX(1L, lround(width * scale)), h = MAX(1L, lround(height * scale));
    size_t stride = (w*4 + 255) & ~(size_t)255;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) return EX_SOFTWARE;
    CGContextRef bitmap = CGBitmapContextCreate(NULL, w, h, 8, stride, srgb,
                                                kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(srgb);
    if (!bitmap) return EX_SOFTWARE;
    int status = EX_OK;
    if (gpu) {
        status = renderGPU(source, bitmap, w, h);
    } else {
        CGRect bounds = CGRectMake(0,0,w,h);
        CGContextSetRGBFillColor(bitmap, 1, 1, 1, 1);
        CGContextFillRect(bitmap, bounds);
        CGContextSetInterpolationQuality(bitmap, kCGInterpolationHigh);
        CGContextDrawImage(bitmap, bounds, source);
    }
    CGImageRef output = status == EX_OK ? CGBitmapContextCreateImage(bitmap) : NULL;
    CGContextRelease(bitmap);
    if (!output) return status == EX_OK ? EX_SOFTWARE : status;
    NSMutableData *jpeg = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)jpeg,
                                                                  CFSTR("public.jpeg"), 1, NULL);
    if (dest) {
        NSDictionary *opts = @{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality:@0.84};
        CGImageDestinationAddImage(dest, output, (__bridge CFDictionaryRef)opts);
        if (!CGImageDestinationFinalize(dest) || !jpeg.length || jpeg.length > MAX_BYTES) status = EX_SOFTWARE;
        CFRelease(dest);
    } else status = EX_SOFTWARE;
    CGImageRelease(output);
    if (status) return status;
    NSMutableData *clean = [NSMutableData data];
    if (!checkedJPEG(jpeg, clean)) return EX_SOFTWARE;
    return fwrite(clean.bytes, 1, clean.length, stdout) == clean.length && !fflush(stdout) ? EX_OK : EX_IOERR;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "cpu") && strcmp(argv[1], "gpu"))) return EX_USAGE;
    alarm(10);
    @autoreleasepool {
        BOOL gpu = !strcmp(argv[1], "gpu");
        NSMutableData *data = [NSMutableData dataWithLength:MAX_BYTES + 1];
        size_t len = fread(data.mutableBytes, 1, data.length, stdin);
        if (ferror(stdin) || !len || len > MAX_BYTES) return EX_DATAERR;
        data.length = len;
        CGImageRef image = decode(data, gpu ? SIZE*2 : SIZE);
        if (!image) return EX_DATAERR;
        int status = preview(image, gpu);
        CGImageRelease(image);
        return status;
    }
}
