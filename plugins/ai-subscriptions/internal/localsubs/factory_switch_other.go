//go:build !darwin

package localsubs

import (
	"os"
	"syscall"
)

// renameExcl falls back to existence check + os.Rename on non-Darwin platforms.
func renameExcl(from, to string) error {
	if _, err := os.Lstat(to); err == nil {
		return syscall.EEXIST
	}
	return os.Rename(from, to)
}
