//go:build !darwin

package engine

import "os"

// Fail closed on a volume without conditional creation. Never follow a
// check for absence with a rename that can overwrite another writer.
func renameLocalNew(from, to string) error {
	if err := os.Link(from, to); err != nil {
		return err
	}
	return os.Remove(from)
}
