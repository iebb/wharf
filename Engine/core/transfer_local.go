package engine

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path"
	"path/filepath"
	"sync"

	"github.com/rclone/rclone/backend/local"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/hash"
	"github.com/rclone/rclone/fs/operations"
	"github.com/rclone/rclone/lib/encoder"
	"golang.org/x/sys/unix"
)

var (
	errLongComponent      = errors.New("The file name is too long for this folder. Use a shorter name.")
	errSourceChanged      = errors.New("The source changed. Check the original before trying again.")
	errDestinationChanged = errors.New("The destination changed. Check the folder before trying again.")
	errVerifyTransfer     = errors.New("Wharf couldn't verify the copy. Check both folders before trying again.")
	errMoveCopyUnverified = errors.New("Wharf couldn't verify the uploaded copy. The original was kept.")
	errMoveUnavailable    = errors.New("Move isn't available between these locations. Use Copy instead.")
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
	if st.Mode&unix.S_IFMT != unix.S_IFREG || st.Ino == 0 || st.Size < 0 {
		return localFile{}, errVerifyTransfer
	}
	return localVersion(name, &st), nil
}

// Match the local backend's standard-to-native name conversion. Never
// verify one path and ask rclone to remove a differently encoded one.
func localTargetName(sp spec, remote string) (string, error) {
	native := filepath.FromSlash(encoder.OS.FromStandardPath(remote))
	if sp.Root == "" || !filepath.IsLocal(native) || filepath.Clean(native) != native || native == "." {
		return "", errVerifyTransfer
	}
	root := encoder.OS.FromStandardPath(filepath.ToSlash(filepath.Clean(sp.Root)))
	return filepath.Join(root, native), nil
}

// Same fields as FolderSelection's DownloadFileIdentity. A missing proof is
// valid only for a provider, never for a local file or directory.
type localDeleteIdentity struct {
	Device             int64  `json:"device"`
	Inode              uint64 `json:"inode"`
	ChangedSeconds     int64  `json:"changedSeconds"`
	ChangedNanoseconds int64  `json:"changedNanoseconds"`
	DirectoryStamp     string `json:"directoryStamp,omitempty"`
}

// Same wire shape as LocalTransferVersion. The path can be rebound while
// the Swift bridge waits on its queue. Check the very snapshot we retain;
// never take a second snapshot between validating and admitting the job.
type approvedLocalFile struct {
	Identity            localDeleteIdentity `json:"identity"`
	Size                int64               `json:"size"`
	ModifiedSeconds     int64               `json:"modifiedSeconds"`
	ModifiedNanoseconds int64               `json:"modifiedNanoseconds"`
}

func (v approvedLocalFile) matches(f localFile) bool {
	return f.name != "" && f.size >= 0 && f.size == v.Size && v.Identity.DirectoryStamp == "" &&
		f.device == uint64(v.Identity.Device) && f.ino == v.Identity.Inode &&
		int64(f.ctime.Sec) == v.Identity.ChangedSeconds && int64(f.ctime.Nsec) == v.Identity.ChangedNanoseconds &&
		int64(f.mtime.Sec) == v.ModifiedSeconds && int64(f.mtime.Nsec) == v.ModifiedNanoseconds
}

type directoryKey struct {
	device int64
	inode  uint64
}

// One process-local generation per selected physical directory, shared by
// simultaneous selections. Store neither paths nor file contents. Selection
// must not queue behind mutationMu and inherit the result of a pending Move.
var directoryStamps sync.Map // directoryKey -> random generation string

func (id *localDeleteIdentity) directoryStamp() string {
	key := directoryKey{id.Device, id.Inode}
	stamp, ok := directoryStamps.Load(key)
	if !ok {
		stamp, _ = directoryStamps.LoadOrStore(key, rand.Text())
	}
	return stamp.(string)
}

// Resolve before writing, while holding mutationMu. The destination root can
// itself be nested or aliased. Let the kernel traverse physical parents rather
// than matching prefixes. No listing or descendant reads. If the chain can't
// be established, refuse the change instead of retiring unrelated approvals.
type changedDirectories []directoryKey

func localAncestors(names ...string) (changedDirectories, error) {
	var dirs changedDirectories
	for _, name := range names {
		if name == "" { // non-local endpoint
			continue
		}
		var last directoryKey
		for dir := filepath.Dir(name); ; {
			var st unix.Stat_t
			if err := unix.Stat(dir, &st); err != nil {
				// Mkdir can create several missing parents. Only existing
				// ancestors could already have a pending confirmation.
				if last == (directoryKey{}) && errors.Is(err, os.ErrNotExist) && filepath.Dir(dir) != dir {
					dir = filepath.Dir(dir)
					continue
				}
				if last != (directoryKey{}) && errors.Is(err, os.ErrPermission) {
					break // above the accessible grant
				}
				return nil, err
			}
			if st.Ino == 0 {
				return nil, errVerifyTransfer
			}
			key := directoryKey{int64(st.Dev), uint64(st.Ino)}
			if key == last {
				break // filesystem root
			}
			dirs = append(dirs, key)
			last = key
			dir += "/.." // filepath.Join would discard a symlinked component
		}
	}
	return dirs, nil
}

func mutationAncestors(sp spec, remotes ...string) (changedDirectories, error) {
	if sp.Kind != "local" {
		return nil, nil
	}
	for i, remote := range remotes {
		name, err := localTargetName(sp, remote)
		if err != nil {
			return nil, err
		}
		remotes[i] = name
	}
	return localAncestors(remotes...)
}

func (dirs changedDirectories) retire() {
	for _, key := range dirs {
		directoryStamps.Delete(key)
	}
}

func (id *localDeleteIdentity) matches(sp spec, remote string, dir bool) bool {
	if sp.Kind != "local" {
		return id == nil
	}
	name, err := localTargetName(sp, remote)
	var st unix.Stat_t
	if id == nil || id.Inode == 0 || (!dir && id.DirectoryStamp != "") || err != nil || unix.Lstat(name, &st) != nil {
		return false
	}
	kind := uint32(unix.S_IFREG)
	if dir {
		// Only compare; never issue or refresh consent in deletePath.
		stamp, ok := directoryStamps.Load(directoryKey{id.Device, id.Inode})
		if !ok || id.DirectoryStamp == "" || id.DirectoryStamp != stamp {
			return false
		}
		kind = unix.S_IFDIR
	}
	return uint32(st.Mode)&unix.S_IFMT == kind && id.Device == int64(st.Dev) && id.Inode == uint64(st.Ino) &&
		id.ChangedSeconds == st.Ctim.Sec && id.ChangedNanoseconds == st.Ctim.Nsec
}

func localEndpoint(sp spec, remote string) (localFile, error) {
	if sp.Kind != "local" {
		return localFile{}, nil
	}
	name, err := localTargetName(sp, remote)
	if err != nil {
		return localFile{}, err
	}
	file, err := inspectLocal(name)
	if errors.Is(err, unix.ENAMETOOLONG) && len(filepath.Base(name)) > 255 {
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

// Tests can change the destination while a local digest is in progress.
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
	src, dst  localFile
	parent    os.FileInfo
	err       error
	copied    string // SHA-256 of the verified stage
	published changedDirectories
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

// A missing destination snapshot is not permission to use the upload path.
// For a free name the selected parent directory is the destination proof.
func (l *localTransfer) hasMoveEvidence() bool {
	return l.err == nil && l.src.name != "" && l.src.ino != 0 && l.src.size >= 0 && l.dst.name != "" &&
		((l.dst.size == -1 && l.parent != nil && l.parent.IsDir()) || (l.dst.size >= 0 && l.dst.ino != 0))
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
	ancestors, err := localAncestors(l.dst.name)
	if err != nil {
		return err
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
	// Even a later verification or removal failure leaves this publication.
	l.published = ancestors
	ancestors.retire()
	// Linking/renaming may change ctime. Pin the published version, but
	// only if it is the inode we just checked, not another writer's file.
	published, err := inspectLocal(l.dst.name)
	if err != nil || !published.sameInode(stage) || published.size != stage.size || published.mtime != stage.mtime {
		return errDestinationChanged
	}
	l.dst = published
	return nil
}

// Verify the final lookup, not a cached digest on the object returned by Copy.
// Provider Hash can itself issue requests or run remote commands. Only the
// local backend can compute a fresh digest here without another provider read.
// Only this post-publication, pre-removal stop gets the non-retryable
// move-copy-unverified result. Staging and source removal have separate codes.
func (l *localTransfer) verifyUpload(ctx context.Context, uploaded, current fs.Object) error {
	if uploaded == nil || current == nil || uploaded.Remote() != current.Remote() || l.copied == "" || current.Size() != l.src.size {
		return errMoveCopyUnverified
	}
	file, ok := current.(*local.Object)
	if !ok {
		return errMoveCopyUnverified
	}
	sum, err := file.Hash(ctx, hash.SHA256)
	if err != nil || sum != l.copied {
		return errMoveCopyUnverified
	}
	return nil
}

// A destination matching its own stage says nothing about which source
// would be removed. Always require a fresh digest of the admitted source.
func (l *localTransfer) verifyMove(ctx context.Context) error {
	if !l.hasMoveEvidence() || l.dst.size < 0 {
		return errMoveUnavailable
	}
	sum, err := l.dst.digest(ctx, errDestinationChanged)
	if err != nil {
		return err
	}
	if sum != l.copied {
		return errDestinationChanged
	}
	sum, err = l.src.digest(ctx, errSourceChanged)
	if err != nil {
		return err
	}
	if sum != l.copied {
		return errSourceChanged
	}
	return nil
}
