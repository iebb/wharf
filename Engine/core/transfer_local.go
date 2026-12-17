package engine

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path"
	"path/filepath"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/lib/encoder"
	"golang.org/x/sys/unix"
)

var (
	errLongComponent      = errors.New("The file name is too long for this folder. Use a shorter name.")
	errSourceChanged      = errors.New("The source changed. Check the original before trying again.")
	errDestinationChanged = errors.New("The destination changed. Check the folder before trying again.")
	errVerifyTransfer     = errors.New("Wharf couldn't verify the copy. Check both folders before trying again.")
)

// Capture identity, mtime and kernel change time before acknowledging a job.
// In particular, a second queued Replace may not replace the first job's new
// inode. Keep full reads off the Swift call queue; they run on the worker.
// A blank name means non-local; size -1 means the name was free.
type localFile struct {
	name         string
	device, ino  uint64
	size         int64
	mtime, ctime unix.Timespec
}

func localVersion(name string, st *unix.Stat_t) localFile {
	return localFile{name, uint64(st.Dev), uint64(st.Ino), st.Size, st.Mtim, st.Ctim}
}

func inspectLocal(name string) (localFile, error) {
	var st unix.Stat_t
	if err := unix.Lstat(name, &st); errors.Is(err, os.ErrNotExist) {
		return localFile{name: name, size: -1}, nil
	} else if err != nil {
		return localFile{}, err
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		return localFile{}, errVerifyTransfer
	}
	return localVersion(name, &st), nil
}

func localEndpoint(sp spec, remote string) (localFile, error) {
	if sp.Kind != "local" {
		return localFile{}, nil
	}
	// Match the local backend's standard-to-native name conversion. Never
	// verify one path and ask rclone to remove a differently encoded one.
	native := filepath.FromSlash(encoder.OS.FromStandardPath(remote))
	if sp.Root == "" || !filepath.IsLocal(native) || filepath.Clean(native) != native || native == "." {
		return localFile{}, errVerifyTransfer
	}
	root := encoder.OS.FromStandardPath(filepath.ToSlash(filepath.Clean(sp.Root)))
	file, err := inspectLocal(filepath.Join(root, native))
	if errors.Is(err, unix.ENAMETOOLONG) && len(filepath.Base(native)) > 255 {
		return localFile{}, errLongComponent
	}
	return file, err
}

func (f localFile) sameInode(other localFile) bool {
	return f.name != "" && other.name != "" && f.size >= 0 && other.size >= 0 && f.device == other.device && f.ino == other.ino
}

func (f localFile) check(changed error) error {
	if f.name == "" {
		return nil
	}
	now, err := inspectLocal(f.name)
	if err != nil {
		return errVerifyTransfer
	}
	if now != f {
		return changed
	}
	return nil
}

// Tests can change the simulated remote while a local digest is in progress.
var checkLocalDigest func(name string)

// Read a fresh descriptor, never a backend's cached hash. Bound both memory
// and the amount read, even if an outside writer keeps extending the file.
func (f localFile) digest(ctx context.Context, changed error) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if f.size < 0 {
		return "", errVerifyTransfer
	}
	if err := f.check(changed); err != nil {
		return "", err
	}
	file, err := os.OpenFile(f.name, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return "", errVerifyTransfer
	}
	defer file.Close()
	var st unix.Stat_t
	if unix.Fstat(int(file.Fd()), &st) != nil || localVersion(f.name, &st) != f {
		return "", errVerifyTransfer
	}
	h := sha256.New()
	buf := make([]byte, min(f.size, 128<<10))
	for left := f.size; left > 0; {
		if err := ctx.Err(); err != nil {
			return "", err
		}
		n, err := io.ReadFull(file, buf[:min(int64(len(buf)), left)])
		if err != nil {
			return "", errVerifyTransfer
		}
		h.Write(buf[:n])
		left -= int64(n)
	}
	if checkLocalDigest != nil {
		checkLocalDigest(f.name)
	}
	return hex.EncodeToString(h.Sum(nil)), f.check(changed)
}

type localTransfer struct {
	src, dst localFile
	parent   os.FileInfo
	err      error
	copied   string // SHA-256 of the verified stage, or the local upload source
}

func admitLocal(src, dst spec, srcPath, dstPath string) *localTransfer {
	l := &localTransfer{}
	l.src, l.err = localEndpoint(src, srcPath)
	if l.err == nil {
		l.dst, l.err = localEndpoint(dst, dstPath)
	}
	if l.err == nil && l.dst.size == -1 {
		// A free name belongs to the selected folder, not its replacement.
		l.parent, l.err = os.Stat(filepath.Dir(l.dst.name))
	}
	return l
}

func (l *localTransfer) check() error {
	if l.err != nil {
		return l.err
	}
	if l.src.sameInode(l.dst) {
		return errDestinationChanged
	}
	if l.parent != nil {
		now, err := os.Stat(filepath.Dir(l.dst.name))
		if err != nil || !os.SameFile(l.parent, now) {
			return errDestinationChanged
		}
	}
	if err := l.src.check(errSourceChanged); err != nil {
		return err
	}
	return l.dst.check(errDestinationChanged)
}

// Let rclone do the real copy (including APFS clones and download checks),
// but only to a short, private staging name on the destination volume.
func (l *localTransfer) stage(ctx context.Context, dst fs.Fs, remote string, src fs.Object, moving bool) error {
	// As for a local text save, replacing by rename must not bypass the
	// target's own read-only flag just because the directory is writable.
	if l.dst.size >= 0 {
		if err := unix.Access(l.dst.name, unix.W_OK); err != nil {
			return err
		}
	}
	dir, err := os.MkdirTemp(filepath.Dir(l.dst.name), ".wharf-*")
	if err != nil {
		return err
	}
	defer os.Remove(dir)
	name := filepath.Join(dir, "payload")
	stageRemote := path.Join(path.Dir(remote), filepath.Base(dir), "payload")
	if _, err := operations.Copy(ctx, dst, nil, stageRemote, src); err != nil {
		os.Remove(name)
		return err
	}
	stage, err := inspectLocal(name)
	if err != nil || stage.size < 0 {
		return errVerifyTransfer
	}
	// Do not discard an unrelated replacement planted at the staging name.
	defer func() {
		if now, err := inspectLocal(name); err == nil && now.sameInode(stage) {
			os.Remove(name)
		}
	}()
	if checkStagedCopy != nil {
		checkStagedCopy(name)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if src.Size() >= 0 && stage.size != src.Size() {
		return errVerifyTransfer
	}
	if l.src.name != "" || moving {
		l.copied, err = stage.digest(ctx, errVerifyTransfer)
		if err != nil {
			return err
		}
	}
	if l.src.name != "" {
		sum, err := l.src.digest(ctx, errSourceChanged)
		if err != nil {
			return err
		}
		if sum != l.copied {
			return errVerifyTransfer
		}
	}
	if err := stage.check(errVerifyTransfer); err != nil {
		return err
	}
	if err := l.check(); err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if l.dst.size == -1 {
		// Atomic no-clobber even if the name was taken after the last check.
		if err := renameLocalNew(name, l.dst.name); err != nil {
			if errors.Is(err, os.ErrExist) {
				return errDestinationChanged
			}
			return err
		}
	} else if err := os.Rename(name, l.dst.name); err != nil {
		return err
	}
	// Linking/renaming may change ctime. Pin the published version, but
	// only if it is the inode we just checked, not another writer's file.
	published, err := inspectLocal(l.dst.name)
	if err != nil || !published.sameInode(stage) || published.size != stage.size || published.mtime != stage.mtime {
		return errDestinationChanged
	}
	l.dst = published
	return nil
}

// Check every local side against the bytes copied, then re-stat both names
// immediately before the move's removal step. A remote side retains its
// existing backend checks; there is no cross-filesystem atomic transaction.
func (l *localTransfer) verifyMove(ctx context.Context) error {
	if l.dst.name != "" {
		sum, err := l.dst.digest(ctx, errDestinationChanged)
		if err != nil {
			return err
		}
		if sum != l.copied {
			return errDestinationChanged
		}
	}
	if l.src.name != "" {
		sum, err := l.src.digest(ctx, errSourceChanged)
		if err != nil {
			return err
		}
		if sum != l.copied {
			return errSourceChanged
		}
	}
	return nil
}
