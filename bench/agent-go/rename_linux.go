package agent

import (
	"fmt"
	"runtime"
	"syscall"
	"unsafe"
)

// Linux renameat2 publishes the directory with an atomic no-replace condition.
func publishPackage(source, dest string) error {
	numbers := map[string]uintptr{"amd64": 316, "arm64": 276, "riscv64": 276, "386": 353, "arm": 382, "ppc64": 357, "ppc64le": 357, "s390x": 347}
	number, ok := numbers[runtime.GOARCH]
	if !ok {
		return fmt.Errorf("atomic package publication unsupported on %s", runtime.GOARCH)
	}
	from, err := syscall.BytePtrFromString(source)
	if err != nil {
		return err
	}
	to, err := syscall.BytePtrFromString(dest)
	if err != nil {
		return err
	}
	atFDCWD := ^uintptr(99)
	_, _, errno := syscall.Syscall6(number, atFDCWD, uintptr(unsafe.Pointer(from)), atFDCWD, uintptr(unsafe.Pointer(to)), 1, 0)
	if errno != 0 {
		return errno
	}
	return nil
}
