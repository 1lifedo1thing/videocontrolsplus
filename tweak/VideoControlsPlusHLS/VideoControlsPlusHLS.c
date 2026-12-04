#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach.h>
#include <libkern/OSCacheControl.h>
#include <CoreFoundation/CoreFoundation.h>
#include <CydiaSubstrate/CydiaSubstrate.h>

static CFStringRef gKeyCanPlayFastForward = NULL;

static int (*orig_fpfsi_CopyProperty)(void *item, CFStringRef key, CFAllocatorRef alloc, CFTypeRef *out) = NULL;

static int hook_fpfsi_CopyProperty(void *item, CFStringRef key, CFAllocatorRef alloc, CFTypeRef *out) {
    int err = orig_fpfsi_CopyProperty(item, key, alloc, out);
    if (err == 0 && out && key && gKeyCanPlayFastForward && CFEqual(key, gKeyCanPlayFastForward)) {
        if (*out != kCFBooleanTrue) {
            if (*out) CFRelease(*out);
            *out = CFRetain(kCFBooleanTrue);
        }
    }
    return err;
}

static int patch_bytes(void *addr, const uint8_t *expected, const uint8_t *patch, size_t len) {
    uint8_t cur[8];
    if (len > sizeof(cur)) return 0;
    memcpy(cur, addr, len);
    if (memcmp(cur, expected, len) != 0) return 0;

    vm_size_t page_sz = (vm_size_t)getpagesize();
    vm_address_t page_start = (vm_address_t)addr & ~(page_sz - 1);
    vm_size_t prot_sz = (((vm_address_t)addr & (page_sz - 1)) + len > page_sz) ? (page_sz * 2) : page_sz;
    if (vm_protect(mach_task_self(), page_start, prot_sz, FALSE, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) {
        return 0;
    }
    memcpy(addr, patch, len);
    vm_protect(mach_task_self(), page_start, prot_sz, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    sys_icache_invalidate(addr, len);
    memcpy(cur, addr, len);
    return memcmp(cur, patch, len) == 0;
}

static void patch_playback_boss_2x5(MSImageRef img) {
    void *sym_setRate       = MSFindSymbol(img, "_FigPlaybackBossSetRate");
    void *sym_scrub         = MSFindSymbol(img, "_bossSetMentorModesToScrub");
    void *sym_setRateAnchor = MSFindSymbol(img, "_FigPlaybackBossSetRateAndAnchorTime");
    if (!sym_setRate || !sym_scrub || !sym_setRateAnchor) return;

    // 1) getPlaybackBossSnippetRate: raise snippet-mode threshold 2.1 -> 2.6 and pass rate through instead of clamping >1.75 to 2.0f
    uint8_t *b1 = (uint8_t *)((uintptr_t)sym_setRate & ~1UL) + 0x384;
    const uint8_t bexp1[8] = { 0xcd, 0xcc, 0xcc, 0xcc, 0xcc, 0xcc, 0x00, 0x40 }; // 2.1 (double)
    const uint8_t bpat1[8] = { 0xcd, 0xcc, 0xcc, 0xcc, 0xcc, 0xcc, 0x04, 0x40 }; // 2.6 (double)

    uint8_t *b2 = (uint8_t *)((uintptr_t)sym_setRate & ~1UL) + 0x2e0;
    const uint8_t bexp2[4] = { 0x4f, 0xf0, 0x80, 0x40 }; // mov.w r0, #0x40000000 (2.0f)
    const uint8_t bpat2[4] = { 0x18, 0xee, 0x10, 0x0a }; // vmov r0, s16

    // 2) VideoMentor options helper: raise PlayIFramesWithMinimumInterval threshold 2.0f -> 2.5f
    uint8_t *b3 = (uint8_t *)((uintptr_t)sym_scrub & ~1UL) + 0x3a2;
    const uint8_t bexp3[4] = { 0x80, 0xef, 0x10, 0x1f }; // vmov.f32 d1, #2.0
    const uint8_t bpat3[4] = { 0x80, 0xef, 0x14, 0x1f }; // vmov.f32 d1, #2.5

    // 3) FigPlaybackBossSetRateAndAnchorTime: raise fast-path / snap threshold 2.0 -> 2.5
    uint8_t *b4 = (uint8_t *)((uintptr_t)sym_setRateAnchor & ~1UL) + 0x15e;
    const uint8_t bexp4[4] = { 0xb0, 0xee, 0x00, 0x9b }; // vmov.f64 d9, #2.0
    const uint8_t bpat4[4] = { 0xb0, 0xee, 0x04, 0x9b }; // vmov.f64 d9, #2.5

    if (!patch_bytes(b1, bexp1, bpat1, 8)) return;
    if (!patch_bytes(b2, bexp2, bpat2, 4)) {
        patch_bytes(b1, bpat1, bexp1, 8);
        return;
    }
    if (!patch_bytes(b3, bexp3, bpat3, 4)) {
        patch_bytes(b2, bpat2, bexp2, 4);
        patch_bytes(b1, bpat1, bexp1, 8);
        return;
    }
    if (!patch_bytes(b4, bexp4, bpat4, 4)) {
        patch_bytes(b3, bpat3, bexp3, 4);
        patch_bytes(b2, bpat2, bexp2, 4);
        patch_bytes(b1, bpat1, bexp1, 8);
    }
}

__attribute__((constructor))
static void hls2x_init(void) {
    const char *mt_path = "/System/Library/Frameworks/MediaToolbox.framework/MediaToolbox";
    MSImageRef img = MSGetImageByName(mt_path);
    if (!img) return;

    patch_playback_boss_2x5(img);

    void *sym_setRateWithFade = MSFindSymbol(img, "_fpfs_SetRateWithFade");
    void *sym_setRateInternal = MSFindSymbol(img, "_fpfs_setRateInternal");
    void *sym_copyProperty    = MSFindSymbol(img, "_fpfsi_CopyProperty");
    void *sym_setRateOnTrack  = MSFindSymbol(img, "_fpfs_SetRateOnTrack");
    CFStringRef *keyPtr       = (CFStringRef *)MSFindSymbol(img, "_kFigPlaybackItemProperty_CanPlayFastForward");

    if (!sym_setRateWithFade || !sym_setRateInternal || !sym_setRateOnTrack || !sym_copyProperty) return;

    uint8_t *p1 = (uint8_t *)((uintptr_t)sym_setRateWithFade & ~1UL) + 0x26e;
    const uint8_t exp1[4] = { 0x87, 0xef, 0x10, 0x1f };
    const uint8_t pat1[4] = { 0x80, 0xef, 0x14, 0x1f }; // vmov.f32 d1, #2.5

    uint8_t *p2 = (uint8_t *)((uintptr_t)sym_setRateInternal & ~1UL) + 0x3c;
    const uint8_t exp2[4] = { 0x87, 0xef, 0x10, 0x0f };
    const uint8_t pat2[4] = { 0x80, 0xef, 0x14, 0x0f }; // vmov.f32 d0, #2.5

    uint8_t *p3 = (uint8_t *)((uintptr_t)sym_setRateOnTrack & ~1UL) + 0x4aa;
    const uint8_t exp3[4] = { 0x87, 0xef, 0x10, 0x9f }; // vmov.f32 d9, #1.0
    const uint8_t pat3[4] = { 0xb0, 0xee, 0x48, 0x9a }; // vmov.f32 s18, s16

    if (!patch_bytes(p1, exp1, pat1, 4)) return;
    if (!patch_bytes(p2, exp2, pat2, 4)) {
        patch_bytes(p1, pat1, exp1, 4);
        return;
    }
    if (!patch_bytes(p3, exp3, pat3, 4)) {
        patch_bytes(p2, pat2, exp2, 4);
        patch_bytes(p1, pat1, exp1, 4);
        return;
    }

    gKeyCanPlayFastForward = (keyPtr && *keyPtr) ? *keyPtr : CFSTR("CanPlayFastForward");
    MSHookFunction(sym_copyProperty, (void *)hook_fpfsi_CopyProperty, (void **)&orig_fpfsi_CopyProperty);

    MSImageRef at_img = MSGetImageByName("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox");
    if (!at_img) return;

    void *sym_enableProc  = MSFindSymbol(at_img, "__ZN12MixerChannel15EnableProcessorEN8AQIONode12EProcessorIDEbP27AudioStreamBasicDescription");
    void *sym_getParamInf = MSFindSymbol(at_img, "__ZN22AUNotQuiteSoSimpleTime16GetParameterInfoEmmR22AudioUnitParameterInfo");
    if (!sym_enableProc || !sym_getParamInf) return;

    uint8_t *at_p1 = (uint8_t *)((uintptr_t)sym_enableProc & ~1UL) + 0x24e;
    const uint8_t at_exp1[4] = { 0x47, 0xf2, 0x6d, 0x40 }; // movw r0, #0x746d ('tm' -> 'iptm')
    const uint8_t at_pat1[4] = { 0x47, 0xf2, 0x6f, 0x40 }; // movw r0, #0x746f ('to' -> 'ipto')

    uint8_t *at_p2 = (uint8_t *)((uintptr_t)sym_getParamInf & ~1UL) + 0x44;
    const uint8_t at_exp2[4] = { 0x4f, 0xf0, 0x80, 0x41 }; // mov.w r1, #0x40000000 (2.0f)
    const uint8_t at_pat2[4] = { 0x4f, 0xf0, 0x81, 0x41 }; // mov.w r1, #0x40800000 (4.0f)

    if (!patch_bytes(at_p1, at_exp1, at_pat1, 4)) return;
    if (!patch_bytes(at_p2, at_exp2, at_pat2, 4)) {
        patch_bytes(at_p1, at_pat1, at_exp1, 4);
    }
}
