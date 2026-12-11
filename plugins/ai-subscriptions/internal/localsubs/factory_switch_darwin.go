//go:build darwin

package localsubs

/*
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>

static int aibro_rename_excl(const char *from, const char *to) {
	if (renamex_np(from, to, RENAME_EXCL) == 0) {
		return 0;
	}
	return errno;
}
*/
import "C"

import (
	"syscall"
	"unsafe"
)

// renameExcl atomically renames from -> to on macOS using renamex_np(..., RENAME_EXCL),
// failing with syscall.EEXIST if the destination already exists.
func renameExcl(from, to string) error {
	cFrom := C.CString(from)
	defer C.free(unsafe.Pointer(cFrom))
	cTo := C.CString(to)
	defer C.free(unsafe.Pointer(cTo))

	if errno := C.aibro_rename_excl(cFrom, cTo); errno != 0 {
		return syscall.Errno(errno)
	}
	return nil
}
