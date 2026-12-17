package engine

import "golang.org/x/sys/unix"

// Darwin (including iOS) can publish without clobbering even when a
// file-provider volume doesn't allow hard links.
func renameLocalNew(from, to string) error {
	return unix.RenamexNp(from, to, unix.RENAME_EXCL)
}
