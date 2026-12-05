//go:build darwin

package codex

/*
#cgo LDFLAGS: -framework Security -framework CoreFoundation
#include <CoreFoundation/CoreFoundation.h>
#include <Security/Security.h>
#include <string.h>

static int aibro_check_static_code_validity(const char *path_cstr, int is_dir, const char *req_cstr) {
    if (path_cstr == NULL || req_cstr == NULL) {
        return 0;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault,
        (const UInt8 *)path_cstr,
        (CFIndex)strlen(path_cstr),
        is_dir ? true : false
    );
    if (url == NULL) {
        return 0;
    }

    SecStaticCodeRef staticCode = NULL;
    OSStatus status = SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &staticCode);
    CFRelease(url);
    if (status != errSecSuccess || staticCode == NULL) {
        return 0;
    }

    CFStringRef reqStr = CFStringCreateWithCString(kCFAllocatorDefault, req_cstr, kCFStringEncodingUTF8);
    if (reqStr == NULL) {
        CFRelease(staticCode);
        return 0;
    }

    SecRequirementRef requirement = NULL;
    status = SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &requirement);
    CFRelease(reqStr);
    if (status != errSecSuccess || requirement == NULL) {
        CFRelease(staticCode);
        return 0;
    }

    // Matches Swift SecCSFlags(rawValue: (1 << 0) | (1 << 4)) => kSecCSCheckAllArchitectures | kSecCSStrictValidate
    SecCSFlags flags = (SecCSFlags)((1u << 0) | (1u << 4));
    status = SecStaticCodeCheckValidity(staticCode, flags, requirement);
    CFRelease(requirement);
    CFRelease(staticCode);
    return status == errSecSuccess ? 1 : 0;
}
*/
import "C"
import "unsafe"

func verifyStaticCodeIdentity(path string, isDir bool, requirement string) bool {
	cPath := C.CString(path)
	defer C.free(unsafe.Pointer(cPath))
	cReq := C.CString(requirement)
	defer C.free(unsafe.Pointer(cReq))
	dirFlag := C.int(0)
	if isDir {
		dirFlag = 1
	}
	return C.aibro_check_static_code_validity(cPath, dirFlag, cReq) == 1
}
