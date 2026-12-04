// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 LEENTTC (KSLengYu)
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <os/log.h>
#include <sys/mman.h>
#include <unistd.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <immintrin.h>

static const char kSidecarFixMarker[] __attribute__((used)) = "SidecarFix-NV";

static BOOL g_use444 = YES;
static BOOL g_debug = NO;

static void *g_orig_lib = NULL;
static int (*fn_NVDecVT_CreateInstance)(void *, void *, void *, void *) = NULL;
static int (*fn_NVEncVT_CreateInstance)(void *, void *, void *, void *) = NULL;
static int (*fn_NVEncVT_Register)(void *, void *, void *, void *) = NULL;
static int (*fn_NVEncVT_RegisterDecoders)(void *, void *, void *, void *) = NULL;

static void ensure_orig(void) {
    if (g_orig_lib) return;
    const char *p = "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt_user.dylib";
    if (access(p, R_OK) != 0) {
        p = "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvencvt_orig.dylib";
    }
    g_orig_lib = dlopen(p, RTLD_NOW | RTLD_LOCAL);
    if (g_orig_lib) {
        fn_NVDecVT_CreateInstance = dlsym(g_orig_lib, "NVDecVT_CreateInstance");
        fn_NVEncVT_CreateInstance = dlsym(g_orig_lib, "NVEncVT_CreateInstance");
        fn_NVEncVT_Register = dlsym(g_orig_lib, "NVEncVT_Register");
        fn_NVEncVT_RegisterDecoders = dlsym(g_orig_lib, "NVEncVT_RegisterDecoders");
    }
}

int NVDecVT_CreateInstance(void *a, void *b, void *c, void *d) {
    ensure_orig();
    return fn_NVDecVT_CreateInstance ? fn_NVDecVT_CreateInstance(a, b, c, d) : 0;
}

int NVEncVT_CreateInstance(void *a, void *b, void *c, void *d) {
    ensure_orig();
    return fn_NVEncVT_CreateInstance ? fn_NVEncVT_CreateInstance(a, b, c, d) : 0;
}

int NVEncVT_Register(void *a, void *b, void *c, void *d) {
    ensure_orig();
    return fn_NVEncVT_Register ? fn_NVEncVT_Register(a, b, c, d) : 0;
}

int NVEncVT_RegisterDecoders(void *a, void *b, void *c, void *d) {
    ensure_orig();
    return fn_NVEncVT_RegisterDecoders ? fn_NVEncVT_RegisterDecoders(a, b, c, d) : 0;
}

static BOOL patch_mem(void *addr, const void *bytes, size_t len) {
    mach_port_t task = mach_task_self();
    uintptr_t page = (uintptr_t)addr & ~(uintptr_t)0xFFF;
    size_t span = ((uintptr_t)addr + len) - page;
    kern_return_t kr = vm_protect(task, (vm_address_t)page, span, FALSE,
                                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        kr = vm_protect(task, (vm_address_t)page, span, FALSE,
                        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_EXECUTE);
    }
    if (kr != KERN_SUCCESS) return NO;
    memcpy(addr, bytes, len);
    vm_protect(task, (vm_address_t)page, span, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    return YES;
}

static const uint8_t *find_pattern_unique(const uint8_t *start, size_t len,
                                          const uint8_t *pat, const uint8_t *mask,
                                          size_t plen, int *out_hits) {
    if (!start || !pat || !mask || plen == 0 || len < plen) {
        if (out_hits) *out_hits = 0;
        return NULL;
    }
    const uint8_t *hit = NULL;
    int hits = 0;
    size_t limit = len - plen;
    for (size_t i = 0; i <= limit; i++) {
        BOOL ok = YES;
        for (size_t j = 0; j < plen; j++) {
            if (mask[j] && start[i + j] != pat[j]) {
                ok = NO;
                break;
            }
        }
        if (ok) {
            hit = start + i;
            hits++;
            if (hits > 1) break;
        }
    }
    if (out_hits) *out_hits = hits;
    return (hits == 1) ? hit : NULL;
}

static void *make_inline_hook(const char *name, void *target, const uint8_t *expected,
                              size_t plen, void *hookfn, int nop_off, int nop_len) {
    if (!target) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-NV: missing symbol %{public}s", name);
        return NULL;
    }
    if (memcmp(target, expected, plen) != 0) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-NV: %{public}s prologue mismatch", name);
        return NULL;
    }
    uint8_t *tramp = (uint8_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                                     MAP_ANON | MAP_PRIVATE, -1, 0);
    if (tramp == MAP_FAILED) return NULL;
    memcpy(tramp, target, plen);
    if (nop_off >= 0 && nop_len > 0) {
        memset(tramp + nop_off, 0x90, (size_t)nop_len);
    }
    tramp[plen] = 0xFF;
    tramp[plen + 1] = 0x25;
    memset(tramp + plen + 2, 0, 4);
    uint64_t ret_addr = (uint64_t)target + plen;
    memcpy(tramp + plen + 6, &ret_addr, 8);

    uint8_t jmp[32];
    jmp[0] = 0x48;
    jmp[1] = 0xB8;
    uint64_t dst = (uint64_t)hookfn;
    memcpy(jmp + 2, &dst, 8);
    jmp[10] = 0xFF;
    jmp[11] = 0xE0;
    for (size_t i = 12; i < plen; i++) jmp[i] = 0x90;

    if (!patch_mem(target, jmp, plen)) {
        munmap(tramp, 4096);
        return NULL;
    }
    os_log(OS_LOG_DEFAULT, "SidecarFix-NV: hooked %{public}s", name);
    return tramp;
}

typedef struct {
    VTCompressionOutputCallback origCB;
    void *origRef;
    int count;
} CBWrap;

static void shim_vt_cb(void *ref, void *srcRef, OSStatus st,
                       VTEncodeInfoFlags flags, CMSampleBufferRef sbuf) {
    CBWrap *w = (CBWrap *)ref;
    w->count++;
    if (st == 0 && sbuf) {
        CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
        size_t dl = 0;
        char *dp = NULL;
        if (bb && CMBlockBufferGetDataPointer(bb, 0, NULL, &dl, &dp) == 0 && dp) {
            size_t off = 0;
            int changed = 0;
            while (off + 5 <= dl) {
                uint32_t nl = ((uint8_t)dp[off] << 24) |
                              ((uint8_t)dp[off + 1] << 16) |
                              ((uint8_t)dp[off + 2] << 8) |
                              (uint8_t)dp[off + 3];
                if (off + 4 + nl > dl) break;
                uint8_t t = ((uint8_t)dp[off + 4] >> 1) & 0x3f;
                if (t == 19) {
                    dp[off + 4] = (char)(((uint8_t)dp[off + 4] & 0x81) | (20 << 1));
                    changed++;
                }
                off += 4 + nl;
            }
            if (changed) {
                CFArrayRef arr = CMSampleBufferGetSampleAttachmentsArray(sbuf, true);
                if (arr && CFArrayGetCount(arr) > 0) {
                    CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(arr, 0);
                    CFDictionarySetValue(d, CFSTR("HEVCSyncSampleNALUnitType"),
                                         (__bridge CFNumberRef)@(20));
                }
                if (g_debug && w->count <= 3) {
                    os_log(OS_LOG_DEFAULT, "SidecarFix-NV: patched nal19->20 count=%d", changed);
                }
            }
        }
    }
    w->origCB(w->origRef, srcRef, st, flags, sbuf);
}

static OSStatus (*g_orig_vtcscwo)(CFAllocatorRef, int32_t, int32_t, CMVideoCodecType,
                                  CFDictionaryRef, CFDictionaryRef, CFAllocatorRef,
                                  VTCompressionOutputCallback, void *, CFDictionaryRef,
                                  VTCompressionSessionRef *) = NULL;
static OSStatus (*g_orig_vtset)(VTSessionRef, CFStringRef, CFTypeRef) = NULL;
static CGDisplayStreamRef (*g_orig_cgds)(CGDirectDisplayID, size_t, size_t, int32_t,
                                         CFDictionaryRef, dispatch_queue_t,
                                         CGDisplayStreamFrameAvailableHandler) = NULL;
static IMP g_orig_pf_base = NULL;
static IMP g_orig_pf_mac = NULL;

static OSStatus hook_VTCSCWO(CFAllocatorRef alloc, int32_t w, int32_t h,
                             CMVideoCodecType codec, CFDictionaryRef encSpec,
                             CFDictionaryRef srcAttr, CFAllocatorRef compAlloc,
                             VTCompressionOutputCallback cb, void *refCon,
                             CFDictionaryRef opts, VTCompressionSessionRef *sessOut) {
    CFMutableDictionaryRef mspec = encSpec
        ? CFDictionaryCreateMutableCopy(NULL, 0, encSpec)
        : CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                    &kCFTypeDictionaryValueCallBacks);
    if (codec == kCMVideoCodecType_HEVC) {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            CFArrayRef l = NULL;
            VTCopyVideoEncoderList(NULL, &l);
            if (l) CFRelease(l);
        });
        CFDictionarySetValue(mspec, CFSTR("EncoderID"), CFSTR("org.nvenc.videoencoder.hevc"));
    }
    VTCompressionOutputCallback passCB = cb;
    void *passRef = refCon;
    if (cb) {
        CBWrap *cw = (CBWrap *)calloc(1, sizeof(CBWrap));
        cw->origCB = cb;
        cw->origRef = refCon;
        passCB = shim_vt_cb;
        passRef = cw;
    }
    OSStatus st = g_orig_vtcscwo(alloc, w, h, codec, mspec, srcAttr, compAlloc,
                                 passCB, passRef, opts, sessOut);
    if (st == 0 && sessOut && *sessOut && codec == kCMVideoCodecType_HEVC) {
        OSStatus (*setp)(VTSessionRef, CFStringRef, CFTypeRef) =
            g_orig_vtset ? g_orig_vtset : VTSessionSetProperty;
        OSStatus s0 = setp(*sessOut, kVTVideoEncoderSpecification_EnableLowLatencyRateControl, kCFBooleanTrue);
        OSStatus s1 = setp(*sessOut, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        OSStatus s2 = setp(*sessOut, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        OSStatus s3 = setp(*sessOut, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
        OSStatus s4 = setp(*sessOut, kVTCompressionPropertyKey_ReferenceBufferCount, (__bridge CFNumberRef)@(1));
        os_log(OS_LOG_DEFAULT,
               "SidecarFix-NV: HEVC session %dx%d 444=%d LL=%d RT=%d AFR=%d Speed=%d refs1=%d",
               w, h, (int)g_use444, (int)s0, (int)s1, (int)s2, (int)s3, (int)s4);
    }
    CFRelease(mspec);
    return st;
}

static OSStatus hook_VTSetProp(VTSessionRef sess, CFStringRef key, CFTypeRef val) {
    if (!sess) return -12902;
    if (key) {
        if (CFEqual(key, kVTCompressionPropertyKey_AllowFrameReordering)) {
            val = kCFBooleanFalse;
        } else if (CFEqual(key, kVTCompressionPropertyKey_RealTime)) {
            val = kCFBooleanTrue;
        } else if (CFEqual(key, kVTCompressionPropertyKey_ReferenceBufferCount)) {
            val = (__bridge CFNumberRef)@(1);
        }
    }
    OSStatus st = g_orig_vtset(sess, key, val);
    if (g_debug && key) {
        os_log(OS_LOG_DEFAULT, "SidecarFix-NV: SetProp(%{public}s) -> %d",
               [[(__bridge NSString *)key description] UTF8String], (int)st);
    }
    if (st != 0 && key && CFEqual(key, kVTCompressionPropertyKey_ProfileLevel)) {
        return 0;
    }
    return st;
}

static void bgra_row_to_444f_avx2(const uint8_t * restrict src,
                                  uint8_t * restrict dstY,
                                  uint8_t * restrict dstUV,
                                  size_t w) {
    size_t x = 0;
    const __m256i mff  = _mm256_set1_epi32(0xFF);
    const __m256i zero = _mm256_setzero_si256();
    const __m256i c255 = _mm256_set1_epi32(255);
    const __m256i c128 = _mm256_set1_epi32(128);
    const __m256i yr   = _mm256_set1_epi32(54);
    const __m256i yg   = _mm256_set1_epi32(183);
    const __m256i yb   = _mm256_set1_epi32(19);
    const __m256i ur   = _mm256_set1_epi32(-29);
    const __m256i ug   = _mm256_set1_epi32(-99);
    const __m256i ub   = _mm256_set1_epi32(128);
    const __m256i vr   = _mm256_set1_epi32(128);
    const __m256i vg   = _mm256_set1_epi32(-116);
    const __m256i vb   = _mm256_set1_epi32(-12);

    for (; x + 8 <= w; x += 8) {
        __m256i px = _mm256_loadu_si256((const __m256i *)(src + x * 4));
        __m256i b = _mm256_and_si256(px, mff);
        __m256i g = _mm256_and_si256(_mm256_srli_epi32(px, 8), mff);
        __m256i r = _mm256_and_si256(_mm256_srli_epi32(px, 16), mff);

        __m256i y32 = _mm256_add_epi32(
            _mm256_add_epi32(_mm256_mullo_epi32(r, yr), _mm256_mullo_epi32(g, yg)),
            _mm256_add_epi32(_mm256_mullo_epi32(b, yb), c128));
        y32 = _mm256_srai_epi32(y32, 8);
        y32 = _mm256_max_epi32(zero, _mm256_min_epi32(c255, y32));

        __m256i cb32 = _mm256_add_epi32(
            _mm256_add_epi32(_mm256_mullo_epi32(r, ur), _mm256_mullo_epi32(g, ug)),
            _mm256_add_epi32(_mm256_mullo_epi32(b, ub), c128));
        cb32 = _mm256_add_epi32(_mm256_srai_epi32(cb32, 8), c128);
        cb32 = _mm256_max_epi32(zero, _mm256_min_epi32(c255, cb32));

        __m256i cr32 = _mm256_add_epi32(
            _mm256_add_epi32(_mm256_mullo_epi32(r, vr), _mm256_mullo_epi32(g, vg)),
            _mm256_add_epi32(_mm256_mullo_epi32(b, vb), c128));
        cr32 = _mm256_add_epi32(_mm256_srai_epi32(cr32, 8), c128);
        cr32 = _mm256_max_epi32(zero, _mm256_min_epi32(c255, cr32));

        __m256i y16 = _mm256_permute4x64_epi64(_mm256_packus_epi32(y32, zero), 0xD8);
        __m128i y8  = _mm_packus_epi16(_mm256_castsi256_si128(y16), _mm_setzero_si128());
        _mm_storel_epi64((__m128i *)(dstY + x), y8);

        __m256i uv32 = _mm256_or_si256(cb32, _mm256_slli_epi32(cr32, 8));
        __m256i uv16 = _mm256_permute4x64_epi64(_mm256_packus_epi32(uv32, zero), 0xD8);
        _mm_storeu_si128((__m128i *)(dstUV + x * 2), _mm256_castsi256_si128(uv16));
    }
    for (; x < w; x++) {
        int b = src[x * 4 + 0];
        int g = src[x * 4 + 1];
        int r = src[x * 4 + 2];
        int y  = (54 * r + 183 * g + 19 * b + 128) >> 8;
        int cb = ((-29 * r - 99 * g + 128 * b + 128) >> 8) + 128;
        int cr = ((128 * r - 116 * g - 12 * b + 128) >> 8) + 128;
        if (y < 0) y = 0; else if (y > 255) y = 255;
        if (cb < 0) cb = 0; else if (cb > 255) cb = 255;
        if (cr < 0) cr = 0; else if (cr > 255) cr = 255;
        dstY[x] = (uint8_t)y;
        dstUV[x * 2 + 0] = (uint8_t)cb;
        dstUV[x * 2 + 1] = (uint8_t)cr;
    }
}

#define CPU444_SLOTS 12
typedef struct {
    CVPixelBufferRef pbs[CPU444_SLOTS];
    IOSurfaceRef surfs[CPU444_SLOTS];
    size_t w;
    size_t h;
    uint32_t idx;
} Cpu444Pool;

static Cpu444Pool *create_cpu444_pool(size_t w, size_t h) {
    Cpu444Pool *pool = (Cpu444Pool *)calloc(1, sizeof(Cpu444Pool));
    if (!pool) return NULL;
    pool->w = w;
    pool->h = h;
    NSDictionary *pbOpts = @{
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (id)kCVPixelBufferExtendedPixelsRightKey: @(12),
        (id)kCVPixelBufferExtendedPixelsBottomKey: @(12),
    };
    for (int i = 0; i < CPU444_SLOTS; i++) {
        CVPixelBufferRef pb = NULL;
        CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h, 0x34343466,
                                          (__bridge CFDictionaryRef)pbOpts, &pb);
        if (cr != kCVReturnSuccess || !pb) {
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: 444f pool alloc[%d] failed (%d)", i, (int)cr);
            for (int j = 0; j < i; j++) CFRelease(pool->pbs[j]);
            free(pool);
            return NULL;
        }
        IOSurfaceRef s = CVPixelBufferGetIOSurface(pb);
        if (!s) {
            CFRelease(pb);
            for (int j = 0; j < i; j++) CFRelease(pool->pbs[j]);
            free(pool);
            return NULL;
        }
        IOSurfaceSetValue(s, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        IOSurfaceSetValue(s, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_P3_D65);
        IOSurfaceSetValue(s, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB);
        IOSurfaceLock(s, 0, NULL);
        void *p0 = IOSurfaceGetBaseAddressOfPlane(s, 0);
        void *p1 = IOSurfaceGetBaseAddressOfPlane(s, 1);
        size_t bpr0 = IOSurfaceGetBytesPerRowOfPlane(s, 0);
        size_t bpr1 = IOSurfaceGetBytesPerRowOfPlane(s, 1);
        size_t h0 = IOSurfaceGetHeightOfPlane(s, 0);
        size_t h1 = IOSurfaceGetHeightOfPlane(s, 1);
        if (p0) memset(p0, 0, bpr0 * h0);
        if (p1) memset(p1, 0x80, bpr1 * h1);
        IOSurfaceUnlock(s, 0, NULL);
        pool->pbs[i] = pb;
        pool->surfs[i] = s;
    }
    return pool;
}

static void convert_bgra_to_444f(IOSurfaceRef src, IOSurfaceRef dst) {
    IOSurfaceLock(src, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceLock(dst, 0, NULL);
    const uint8_t *srcBase = (const uint8_t *)IOSurfaceGetBaseAddress(src);
    size_t srcBPR = IOSurfaceGetBytesPerRow(src);
    size_t sw = IOSurfaceGetWidth(src);
    size_t sh = IOSurfaceGetHeight(src);
    uint8_t *dstYBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(dst, 0);
    uint8_t *dstUVBase = (uint8_t *)IOSurfaceGetBaseAddressOfPlane(dst, 1);
    size_t dstYBPR = IOSurfaceGetBytesPerRowOfPlane(dst, 0);
    size_t dstUVBPR = IOSurfaceGetBytesPerRowOfPlane(dst, 1);
    size_t dw = IOSurfaceGetWidthOfPlane(dst, 0);
    size_t dh = IOSurfaceGetHeightOfPlane(dst, 0);
    size_t copyW = sw < dw ? sw : dw;
    size_t copyH = sh < dh ? sh : dh;
    if (srcBase && dstYBase && dstUVBase && copyW > 0 && copyH > 0) {
        const size_t bands = 16;
        dispatch_queue_t dq = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
        dispatch_apply(bands, dq, ^(size_t band) {
            size_t y0 = (copyH * band) / bands;
            size_t y1 = (copyH * (band + 1)) / bands;
            for (size_t y = y0; y < y1; y++) {
                bgra_row_to_444f_avx2(srcBase + y * srcBPR,
                                      dstYBase + y * dstYBPR,
                                      dstUVBase + y * dstUVBPR,
                                      copyW);
            }
        });
    }
    IOSurfaceUnlock(dst, 0, NULL);
    IOSurfaceUnlock(src, kIOSurfaceLockReadOnly, NULL);
}

static CGDisplayStreamRef hook_CGDS_DQ(CGDirectDisplayID disp, size_t w, size_t h,
                                       int32_t fmt, CFDictionaryRef props,
                                       dispatch_queue_t q,
                                       CGDisplayStreamFrameAvailableHandler handler) {
    NSMutableDictionary *mp = props
        ? [(__bridge NSDictionary *)props mutableCopy]
        : [NSMutableDictionary dictionary];
    [mp removeObjectForKey:@"kCGDisplayStreamUseVideoToolbox"];
    [mp removeObjectForKey:@"CGDisplayStreamBackgroundColor"];

    BOOL use_cpu444 = g_use444 && (w >= 1000 && h >= 1000);
    if (use_cpu444) {
        fmt = 0x42475241; /* BGRA: bypass WindowServer ScaleTextureRectToTexture444 stall */
        [mp removeObjectForKey:@"kCGDisplayStreamIOSurfaceProperties"];
        [mp removeObjectForKey:@"kCGDisplayStreamColorSpace"];
    }

    Cpu444Pool *cpuPool = use_cpu444 ? create_cpu444_pool(w, h) : NULL;
    __block double rate_t0 = CFAbsoluteTimeGetCurrent();
    __block double last_st0_t = 0.0, gap_sum = 0.0, gap_max = 0.0;
    __block int rate_st0 = 0, rate_st1 = 0, gap_cnt = 0;
    __block double h_sum = 0.0, h_max = 0.0, csc_sum = 0.0, csc_max = 0.0;

    CGDisplayStreamFrameAvailableHandler wh = handler ? ^(CGDisplayStreamFrameStatus status,
                                                         uint64_t t,
                                                         IOSurfaceRef surf,
                                                         CGDisplayStreamUpdateRef upd) {
        double cb_enter = g_debug ? CFAbsoluteTimeGetCurrent() : 0.0;
        IOSurfaceRef passSurf = surf;
        double csc_ms = 0.0;
        if (cpuPool && status == 0 && surf != NULL) {
            IOSurfaceRef chosen = NULL;
            for (int k = 0; k < CPU444_SLOTS; k++) {
                uint32_t sidx = (cpuPool->idx + (uint32_t)k) % CPU444_SLOTS;
                if (!IOSurfaceIsInUse(cpuPool->surfs[sidx])) {
                    chosen = cpuPool->surfs[sidx];
                    cpuPool->idx = (sidx + 1) % CPU444_SLOTS;
                    break;
                }
            }
            if (!chosen) {
                chosen = cpuPool->surfs[cpuPool->idx];
                cpuPool->idx = (cpuPool->idx + 1) % CPU444_SLOTS;
            }
            double tc0 = g_debug ? CFAbsoluteTimeGetCurrent() : 0.0;
            convert_bgra_to_444f(surf, chosen);
            if (g_debug) csc_ms = (CFAbsoluteTimeGetCurrent() - tc0) * 1000.0;
            passSurf = chosen;
        }
        double h0 = g_debug ? CFAbsoluteTimeGetCurrent() : 0.0;
        handler(status, t, passSurf, upd);
        if (g_debug) {
            double now = CFAbsoluteTimeGetCurrent();
            double hms = (now - h0) * 1000.0;
            if (status == 0) {
                rate_st0++;
                h_sum += hms;
                if (hms > h_max) h_max = hms;
                csc_sum += csc_ms;
                if (csc_ms > csc_max) csc_max = csc_ms;
                if (last_st0_t > 0.0) {
                    double gms = (cb_enter - last_st0_t) * 1000.0;
                    gap_sum += gms;
                    gap_cnt++;
                    if (gms > gap_max) gap_max = gms;
                }
                last_st0_t = cb_enter;
            } else {
                rate_st1++;
            }
            double dt = now - rate_t0;
            if (dt >= 1.0 && (rate_st0 > 0 || rate_st1 > 0)) {
                os_log(OS_LOG_DEFAULT,
                       "SidecarFix-NV: CGDS_RATE st0=%d st1=%d dt=%.3f h_avg=%.2fms csc_avg=%.2fms csc_max=%.2fms gap_avg=%.1fms gap_max=%.1fms",
                       rate_st0, rate_st1, dt,
                       rate_st0 > 0 ? (h_sum / rate_st0) : 0.0,
                       rate_st0 > 0 ? (csc_sum / rate_st0) : 0.0,
                       csc_max,
                       gap_cnt > 0 ? (gap_sum / gap_cnt) : 0.0,
                       gap_max);
                rate_t0 = now;
                rate_st0 = 0; rate_st1 = 0; gap_cnt = 0;
                h_sum = 0.0; h_max = 0.0; csc_sum = 0.0; csc_max = 0.0; gap_sum = 0.0; gap_max = 0.0;
            }
        }
    } : nil;

    CGDisplayStreamRef ds = g_orig_cgds(disp, w, h, fmt, (__bridge CFDictionaryRef)mp, q, wh);
    os_log(OS_LOG_DEFAULT, "SidecarFix-NV: CGDisplayStream disp=%u %zux%zu fmt=0x%x cpu444=%d -> %p",
           disp, w, h, (unsigned)fmt, (int)(cpuPool != NULL), ds);
    return ds;
}

static BOOL yes_imp(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return YES;
}
static BOOL yes_mode_imp(id self, SEL _cmd, NSInteger mode) {
    (void)self; (void)_cmd; (void)mode;
    return YES;
}
static uint32_t one_u32(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return 1;
}
static uint32_t one_u32_1(id self, SEL _cmd, NSInteger a1) {
    (void)self; (void)_cmd; (void)a1;
    return 1;
}
static uint32_t one_u32_2(id self, SEL _cmd, NSInteger a1, NSInteger a2) {
    (void)self; (void)_cmd; (void)a1; (void)a2;
    return 1;
}
static NSArray *pf_hook_common(id self, SEL _cmd, IMP orig) {
    NSArray *r = ((NSArray *(*)(id, SEL))orig)(self, _cmd);
    if (!g_use444) return r;
    NSMutableArray *m = [NSMutableArray arrayWithObject:@(0x34343466)];
    if (r) {
        for (id x in r) {
            if (![x isEqual:@(0x34343466)]) [m addObject:x];
        }
    }
    return m;
}
static NSArray *pf_base(id s, SEL c) { return pf_hook_common(s, c, g_orig_pf_base); }
static NSArray *pf_mac(id s, SEL c)  { return pf_hook_common(s, c, g_orig_pf_mac); }

static void patch_videoprocessing(void) {
    uint8_t *vcp = (uint8_t *)dlsym(RTLD_DEFAULT, "VCPCompressionSessionCreate");
    if (vcp) {
        /* Patch 1: allow hvc1 codec gate (skip jz at +5 -> NOP 2 bytes) */
        const uint8_t p1[] = {0x3d,0x31,0x63,0x76,0x68, 0x74,0x00, 0x3d,0x63,0x76,0x68,0x6f};
        const uint8_t m1[] = {1,1,1,1,1, 1,0, 1,1,1,1,1};
        int h1 = 0;
        const uint8_t *hit1 = find_pattern_unique(vcp, 0x2000, p1, m1, sizeof(p1), &h1);
        if (hit1) {
            const uint8_t n2[2] = {0x90, 0x90};
            BOOL ok = patch_mem((void *)(hit1 + 5), n2, 2);
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP gate patch +%td ok=%d", hit1 + 5 - vcp, (int)ok);
        } else {
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP gate pattern not unique (hits=%d)", h1);
        }

        /* Patch 2: skip ftvp override write (NOP 6 bytes at +8) */
        const uint8_t p2[] = {0xb9,0x70,0x76,0x74,0x66, 0x0f,0x44,0xc8, 0x89,0x8d,0x00,0x00,0xff,0xff};
        const uint8_t m2[] = {1,1,1,1,1, 1,1,1, 1,1,0,0,1,1};
        int h2 = 0;
        const uint8_t *hit2 = find_pattern_unique(vcp, 0x2000, p2, m2, sizeof(p2), &h2);
        if (hit2) {
            const uint8_t n6[6] = {0x90, 0x90, 0x90, 0x90, 0x90, 0x90};
            BOOL ok = patch_mem((void *)(hit2 + 8), n6, 6);
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP ftvp patch +%td ok=%d", hit2 + 8 - vcp, (int)ok);
        } else {
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP ftvp pattern not unique (hits=%d)", h2);
        }
    }

    const void *vp_base = NULL;
    uint32_t vcnt = _dyld_image_count();
    for (uint32_t i = 0; i < vcnt; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (nm && strlen(nm) >= 16 && strcmp(nm + strlen(nm) - 16, "/VideoProcessing") == 0) {
            vp_base = _dyld_get_image_header(i);
            break;
        }
    }
    if (vp_base) {
        unsigned long text_sz = 0;
        const uint8_t *text_ptr = getsectiondata((const struct mach_header_64 *)vp_base,
                                                 "__TEXT", "__text", &text_sz);
        const uint8_t p3[] = {0x84,0xc0, 0x74,0x00, 0x49,0x8b,0xb4,0x24,0x00,0x00,0x00,0x00,
                              0x41,0x8b,0x44,0x24,0x00, 0x31,0xd2, 0x3d,0x30,0x63,0x76,0x68};
        const uint8_t m3[] = {1,1, 1,0, 1,1,1,1,0,0,1,1, 1,1,1,1,0, 1,1, 1,1,1,1,1};
        int h3 = 0;
        const uint8_t *hit3 = find_pattern_unique(text_ptr, (size_t)text_sz, p3, m3, sizeof(p3), &h3);
        if (hit3) {
            const uint8_t jmpb = 0xeb;
            BOOL ok = patch_mem((void *)(hit3 + 2), &jmpb, 1);
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP EOD patch +%td ok=%d",
                   hit3 + 2 - (const uint8_t *)vp_base, (int)ok);
        } else {
            os_log(OS_LOG_DEFAULT, "SidecarFix-NV: VCP EOD pattern not unique (hits=%d)", h3);
        }
    }
}

__attribute__((constructor))
static void shim_init(void) {
    const char *dis = getenv("SIDECARFIX_DISABLE");
    if (dis && strcmp(dis, "1") == 0) return;

    const char *pn = getprogname();
    if (!pn) return;
    if (strcmp(pn, "avconferenced") != 0 &&
        strcmp(pn, "SidecarDisplayAgent") != 0 &&
        strncmp(pn, "vcp", 3) != 0) {
        return;
    }

    const char *mode = getenv("SIDECARFIX_MODE");
    g_use444 = !(mode && strcmp(mode, "420") == 0);
    const char *dbg = getenv("SIDECARFIX_DEBUG");
    g_debug = (dbg && strcmp(dbg, "1") == 0);

    if (g_use444) setenv("NVMTL_NVENC_HEVC_444", "1", 1);
    setenv("NVENCVT_DEPTH", "1", 1);

    void *p1 = dlsym(RTLD_DEFAULT, "VTCompressionSessionCreateWithOptions");
    const uint8_t exp1[20] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x53,0x48,0x81,0xec,0x78,0x01,0x00,0x00};
    g_orig_vtcscwo = make_inline_hook("VTCompressionSessionCreateWithOptions", p1, exp1, 20, hook_VTCSCWO, -1, 0);

    void *p2 = dlsym(RTLD_DEFAULT, "VTSessionSetProperty");
    const uint8_t exp2[15] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x53,0x50,0x48,0x85,0xff,0x74,0x39};
    g_orig_vtset = make_inline_hook("VTSessionSetProperty", p2, exp2, 15, hook_VTSetProp, 13, 2);

    void *p3 = dlsym(RTLD_DEFAULT, "CGDisplayStreamCreateWithDispatchQueue");
    const uint8_t exp3[13] = {0x55,0x48,0x89,0xe5,0x41,0x57,0x41,0x56,0x53,0x48,0x83,0xec,0x38};
    g_orig_cgds = make_inline_hook("CGDisplayStreamCreateWithDispatchQueue", p3, exp3, 13, hook_CGDS_DQ, -1, 0);

    dlopen("/System/Library/PrivateFrameworks/AVConference.framework/AVConference", RTLD_LAZY | RTLD_GLOBAL);
    dlopen("/System/Library/PrivateFrameworks/VideoProcessing.framework/VideoProcessing", RTLD_LAZY | RTLD_GLOBAL);

    const char *clsNames[] = {"VCHardwareSettings", "VCHardwareSettingsMac", "VCModeSpecificHardwareSettings"};
    const char *boolSels[] = {
        "vcpSupportsHEVCEncoder", "supportVCPEncoderHEVC", "isHEVCEncodeSupported",
        "canDoHEVC", "supportHEVC", "supportsHEVCEncoding"
    };
    for (int ci = 0; ci < 3; ci++) {
        Class C = NSClassFromString(@(clsNames[ci]));
        if (!C) continue;
        for (int si = 0; si < 6; si++) {
            SEL s = sel_registerName(boolSels[si]);
            Method m = class_getInstanceMethod(C, s);
            if (m) method_setImplementation(m, (IMP)yes_imp);
            Method cm = class_getClassMethod(C, s);
            if (cm) method_setImplementation(cm, (IMP)yes_imp);
        }
        Method mm = class_getInstanceMethod(C, sel_registerName("isHEVCEncodeSupportedForHardwareSettingsMode:"));
        if (mm) method_setImplementation(mm, (IMP)yes_mode_imp);
    }

    Class cBase = NSClassFromString(@"VCHardwareSettings");
    Class cMac  = NSClassFromString(@"VCHardwareSettingsMac");
    if (cBase) {
        Method m = class_getInstanceMethod(cBase, @selector(pixelFormatCollections));
        if (m) g_orig_pf_base = method_setImplementation(m, (IMP)pf_base);
        Method m1 = class_getClassMethod(cBase, @selector(tilesPerVideoFrameForHardwareSettingsMode:));
        if (m1) method_setImplementation(m1, (IMP)one_u32_1);
        Method m2 = class_getClassMethod(cBase, @selector(tilesPerVideoFrameForHardwareSettingsMode:hdrMode:));
        if (m2) method_setImplementation(m2, (IMP)one_u32_2);
    }
    if (cMac) {
        Method m = class_getInstanceMethod(cMac, @selector(pixelFormatCollections));
        if (m) g_orig_pf_mac = method_setImplementation(m, (IMP)pf_mac);
    }
    Class cMode = NSClassFromString(@"VCModeSpecificHardwareSettings");
    if (cMode) {
        Method m3 = class_getInstanceMethod(cMode, @selector(tilesPerVideoFrame));
        if (m3) method_setImplementation(m3, (IMP)one_u32);
        Method m4 = class_getInstanceMethod(cMode, @selector(numTilesPerVideoFrameForHDRMode:));
        if (m4) method_setImplementation(m4, (IMP)one_u32_1);
    }
    Class cRule = NSClassFromString(@"VCVideoRuleCollectionsScreenSecondary");
    if (cRule) {
        Method m5 = class_getClassMethod(cRule, @selector(tilesPerFrame));
        if (m5) method_setImplementation(m5, (IMP)one_u32);
    }
    Class cNeg = NSClassFromString(@"AVCMediaStreamNegotiatorSettings");
    if (cNeg) {
        Method m6 = class_getInstanceMethod(cNeg, @selector(tilesPerFrame));
        if (m6) method_setImplementation(m6, (IMP)one_u32);
    }

    patch_videoprocessing();
    os_log(OS_LOG_DEFAULT, "SidecarFix-NV: ready in %{public}s (444=%d 1-tile debug=%d)",
           pn, (int)g_use444, (int)g_debug);
}
