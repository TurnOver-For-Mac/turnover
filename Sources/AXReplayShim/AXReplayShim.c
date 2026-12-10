// SPDX-License-Identifier: GPL-3.0-or-later
#include "AXReplayShim.h"
#include <stdbool.h>

#define DYLD_INTERPOSE(_replacement, _replacee) \
    __attribute__((used)) static struct { const void *replacement; const void *replacee; } _interpose_##_replacee \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&_replacement, (const void *)(unsigned long)&_replacee };

// The tests load and unload recordings on the main thread while work a test started can still be asking from
// another thread. Each replacement below reads a callback once, into a local, and calls that: reading the global
// again to call it could find it emptied in between and call NULL (a copy on the build machines, 4 Dec 2026: signal 11
// in my_CopyMultipleAttributeValues, from a web page walk on a background queue). A callback called after an unload
// finds no recording and answers that the element is gone.
#define LOAD(x) __atomic_load_n(&(x), __ATOMIC_ACQUIRE)
#define STORE(x, v) __atomic_store_n(&(x), (v), __ATOMIC_RELEASE)

static pid_t floorPid = 0;
static axreplay_attr_fn attrFn; static axreplay_names_fn attrNamesFn, paramNamesFn, actionNamesFn;
static axreplay_param_fn paramFn; static axreplay_action_fn actionFn; static axreplay_set_fn setFn;

void axreplay_install(pid_t floor, axreplay_attr_fn attr, axreplay_names_fn attrNames, axreplay_names_fn paramNames,
                      axreplay_names_fn actionNames, axreplay_param_fn param, axreplay_action_fn action, axreplay_set_fn set) {
    STORE(floorPid, floor); STORE(attrFn, attr); STORE(attrNamesFn, attrNames); STORE(paramNamesFn, paramNames);
    STORE(actionNamesFn, actionNames); STORE(paramFn, param); STORE(actionFn, action); STORE(setFn, set);
}

bool axreplay_handles(AXUIElementRef element) {
    pid_t floor = LOAD(floorPid);
    if (floor == 0 || element == NULL) return false;
    pid_t p = 0;
    AXUIElementGetPid(element, &p);
    return p >= floor;
}

static AXError my_CopyAttributeValue(AXUIElementRef e, CFStringRef a, CFTypeRef *v) {
    axreplay_attr_fn myAttrFn = LOAD(attrFn);
    if (axreplay_handles(e) && myAttrFn) return myAttrFn(e, a, v);
    return AXUIElementCopyAttributeValue(e, a, v);
}
static AXError my_GetAttributeValueCount(AXUIElementRef e, CFStringRef a, CFIndex *count) {
    axreplay_attr_fn myAttrFn = LOAD(attrFn);
    if (axreplay_handles(e) && myAttrFn) {
        CFTypeRef v = NULL;
        AXError err = myAttrFn(e, a, &v);
        if (err != kAXErrorSuccess) { if (v) CFRelease(v); return err; }
        if (!v || CFGetTypeID(v) != CFArrayGetTypeID()) {
            if (v) CFRelease(v);
            return kAXErrorIllegalArgument;
        }
        *count = CFArrayGetCount(v);
        if (v) CFRelease(v);
        return kAXErrorSuccess;
    }
    return AXUIElementGetAttributeValueCount(e, a, count);
}
// Bounded-array reads must also hit the replay provider, rather than accidentally asking a real process (#166).
static AXError my_CopyAttributeValues(AXUIElementRef e, CFStringRef a, CFIndex index, CFIndex maxValues, CFArrayRef *values) {
    axreplay_attr_fn myAttrFn = LOAD(attrFn);
    if (axreplay_handles(e) && myAttrFn) {
        CFTypeRef v = NULL;
        AXError err = myAttrFn(e, a, &v);
        if (err != kAXErrorSuccess) { if (v) CFRelease(v); return err; }
        if (!v || CFGetTypeID(v) != CFArrayGetTypeID() || index < 0 || maxValues < 0) {
            if (v) CFRelease(v);
            return kAXErrorIllegalArgument;
        }
        CFIndex count = CFArrayGetCount(v);
        if (index > count || (index == count && count > 0)) { CFRelease(v); return kAXErrorIllegalArgument; }
        CFIndex length = MIN(maxValues, count - index);
        CFMutableArrayRef out = CFArrayCreateMutable(NULL, length, &kCFTypeArrayCallBacks);
        for (CFIndex i = index; i < index + length; i++) CFArrayAppendValue(out, CFArrayGetValueAtIndex(v, i));
        CFRelease(v); *values = out;
        return kAXErrorSuccess;
    }
    return AXUIElementCopyAttributeValues(e, a, index, maxValues, values);
}
static AXError my_CopyAttributeNames(AXUIElementRef e, CFArrayRef *names) {
    axreplay_names_fn myAttrNamesFn = LOAD(attrNamesFn);
    if (axreplay_handles(e) && myAttrNamesFn) return myAttrNamesFn(e, names);
    return AXUIElementCopyAttributeNames(e, names);
}
static AXError my_CopyParameterizedAttributeNames(AXUIElementRef e, CFArrayRef *names) {
    axreplay_names_fn myParamNamesFn = LOAD(paramNamesFn);
    if (axreplay_handles(e) && myParamNamesFn) return myParamNamesFn(e, names);
    return AXUIElementCopyParameterizedAttributeNames(e, names);
}
static AXError my_CopyActionNames(AXUIElementRef e, CFArrayRef *names) {
    axreplay_names_fn myActionNamesFn = LOAD(actionNamesFn);
    if (axreplay_handles(e) && myActionNamesFn) return myActionNamesFn(e, names);
    return AXUIElementCopyActionNames(e, names);
}
static AXError my_CopyParameterizedAttributeValue(AXUIElementRef e, CFStringRef a, CFTypeRef p, CFTypeRef *v) {
    axreplay_param_fn myParamFn = LOAD(paramFn);
    if (axreplay_handles(e) && myParamFn) return myParamFn(e, a, p, v);
    return AXUIElementCopyParameterizedAttributeValue(e, a, p, v);
}
static AXError my_PerformAction(AXUIElementRef e, CFStringRef action) {
    axreplay_action_fn myActionFn = LOAD(actionFn);
    if (axreplay_handles(e) && myActionFn) return myActionFn(e, action);
    return AXUIElementPerformAction(e, action);
}
static AXError my_SetAttributeValue(AXUIElementRef e, CFStringRef a, CFTypeRef v) {
    axreplay_set_fn mySetFn = LOAD(setFn);
    if (axreplay_handles(e) && mySetFn) return mySetFn(e, a, v);
    return AXUIElementSetAttributeValue(e, a, v);
}
static AXError my_IsAttributeSettable(AXUIElementRef e, CFStringRef a, Boolean *settable) {
    axreplay_attr_fn myAttrFn = LOAD(attrFn);
    if (axreplay_handles(e)) {
        *settable = true;
        // 14 Nov 2026: native focus adoption must distinguish a browse page from an editable web area.
        // Fixtures may name read-only attributes; absent metadata preserves the original replay behaviour.
        CFTypeRef readOnly = NULL;
        if (myAttrFn && myAttrFn(e, CFSTR("AXReplayReadOnlyAttributes"), &readOnly) == kAXErrorSuccess && readOnly &&
            CFGetTypeID(readOnly) == CFArrayGetTypeID()) {
            CFArrayRef names = (CFArrayRef)readOnly;
            if (CFArrayContainsValue(names, CFRangeMake(0, CFArrayGetCount(names)), a)) *settable = false;
        }
        if (readOnly) CFRelease(readOnly);
        return kAXErrorSuccess;
    }
    return AXUIElementIsAttributeSettable(e, a, settable);
}
static AXError my_CopyMultipleAttributeValues(AXUIElementRef e, CFArrayRef attributes, AXCopyMultipleAttributeOptions options, CFArrayRef *values) {
    axreplay_attr_fn myAttrFn = LOAD(attrFn);
    if (axreplay_handles(e) && myAttrFn) {
        CFIndex n = CFArrayGetCount(attributes);
        CFMutableArrayRef out = CFArrayCreateMutable(NULL, n, &kCFTypeArrayCallBacks);
        for (CFIndex i = 0; i < n; i++) {
            CFTypeRef v = NULL;
            AXError err = myAttrFn(e, (CFStringRef)CFArrayGetValueAtIndex(attributes, i), &v);
            if (err != kAXErrorSuccess) {
                if (v) CFRelease(v);
                if (options & kAXCopyMultipleAttributeOptionStopOnError) { CFRelease(out); return err; }
                AXValueRef errorValue = AXValueCreate(kAXValueAXErrorType, &err);
                CFArrayAppendValue(out, errorValue); CFRelease(errorValue);
            } else if (v) { CFArrayAppendValue(out, v); CFRelease(v); }
            else CFArrayAppendValue(out, kCFNull);
        }
        *values = out;
        return kAXErrorSuccess;
    }
    return AXUIElementCopyMultipleAttributeValues(e, attributes, options, values);
}

DYLD_INTERPOSE(my_CopyAttributeValue, AXUIElementCopyAttributeValue)
DYLD_INTERPOSE(my_GetAttributeValueCount, AXUIElementGetAttributeValueCount)
DYLD_INTERPOSE(my_CopyAttributeValues, AXUIElementCopyAttributeValues)
DYLD_INTERPOSE(my_CopyAttributeNames, AXUIElementCopyAttributeNames)
DYLD_INTERPOSE(my_CopyParameterizedAttributeNames, AXUIElementCopyParameterizedAttributeNames)
DYLD_INTERPOSE(my_CopyActionNames, AXUIElementCopyActionNames)
DYLD_INTERPOSE(my_CopyParameterizedAttributeValue, AXUIElementCopyParameterizedAttributeValue)
DYLD_INTERPOSE(my_PerformAction, AXUIElementPerformAction)
DYLD_INTERPOSE(my_SetAttributeValue, AXUIElementSetAttributeValue)
DYLD_INTERPOSE(my_IsAttributeSettable, AXUIElementIsAttributeSettable)
DYLD_INTERPOSE(my_CopyMultipleAttributeValues, AXUIElementCopyMultipleAttributeValues)
