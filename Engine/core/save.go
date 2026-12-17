package engine

// Editor saves. A save never deletes the file it replaces before the new
// text is in place under that name:
//
//   - Local files are written natively: a private temporary file in the same
//     folder takes the original's mode and owner, then an atomic rename (or,
//     for a new file, a hard link or exclusive rename that refuses a taken
//     name).
//   - Backends that rename over an existing name (WebDAV, FTP, SFTP with
//     posix-rename) rename the temporary copy over it.
//   - Where that is refused (SMB), or where rclone would delete the
//     destination first (SFTP without posix-rename), the original is renamed
//     aside, the copy renamed in, and the original removed only afterwards.
//     Any failure renames the original back, never over a file another
//     client created meanwhile: then both files stay and are named in the
//     error. SFTP and SMB refuse that rename themselves; elsewhere the name
//     is checked just before it.
//
// A leftover temporary or original that can't be removed after a
// successful save is returned as "leftover" so the app can say so.
//   - S3 has no rename; a single PUT replaces the object whole.
//
// The expected version (or, for a copy, the name being free) is checked
// before the upload and again immediately before the commit; on the swap
// path the displaced original itself is checked. None of these backends
// offers compare-and-swap through rclone, so a change made in the moment
// between the last check and the rename (or PUT) can still be replaced. The
// local creation of a new file is conditional.
//
// Limits: on WebDAV, FTP, SMB and S3 the replacement gets the server's
// default permissions for a new file; rclone neither reads nor sets them
// there. Locally and on SFTP the POSIX mode (and locally the owner) is kept;
// an SFTP server that won't make the temporary file at least as private as
// the original refuses the save before the text is uploaded. ACLs and
// extended attributes are not copied anywhere.

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"os"
	"path"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/pkg/sftp"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/object"
	"golang.org/x/crypto/ssh"
)

// saveHook runs after the temporary copy is written and before the save is
// checked again. Tests use it to change the file mid-save.
var saveHook func(remote string)

// cleanupTimeout bounds removing a temporary copy or putting an original
// back, which must work even after the save's own deadline has passed.
const cleanupTimeout = 30 * time.Second

type textSave struct {
	data []byte
	// The version the editor opened; nil when replacing regardless.
	expected   *fileVersion
	createOnly bool
}

// saveRefused is a save the engine declined, reported with its own code.
type saveRefused struct {
	code    string
	message string
	data    map[string]any
}

func (e *saveRefused) Error() string { return e.code + " " + e.message }

func changedRefusal(data []byte, mod string) *saveRefused {
	changed := map[string]any{"exists": true, "size": int64(len(data)), "sha256": digest(data)}
	if mod != "" {
		changed["modTime"] = mod
	}
	return &saveRefused{code: "changed", data: changed}
}

// partialSave: the new text is under the temporary name and the original
// name no longer holds the file (or holds another client's). With a
// backup, the original is there.
type partialSave struct {
	temp   string
	backup string
	err    error
}

func (p *partialSave) Error() string { return p.err.Error() }

// tempRetained: the save failed and its temporary copy could not be removed.
type tempRetained struct {
	temp string
	err  error
}

func (t *tempRetained) Error() string { return t.err.Error() }
func (t *tempRetained) Unwrap() error { return t.err }

// saveFailure encodes a failed save. Partial saves and kept temporary
// copies name the files so the app can tell the person where they are.
func saveFailure(err error, secrets []string) string {
	var partial *partialSave
	if errors.As(err, &partial) {
		data := map[string]any{"tempName": partial.temp}
		if partial.backup != "" {
			data["backupName"] = partial.backup
		}
		return failData("partial", "", data)
	}
	data := map[string]any{}
	var retained *tempRetained
	if errors.As(err, &retained) {
		data["tempName"] = retained.temp
		data["retained"] = true
		err = retained.err
	}
	code, message := classify(err, secrets)
	var refused *saveRefused
	if errors.As(err, &refused) {
		code, message = refused.code, refused.message
		for key, value := range refused.data {
			data[key] = value
		}
	}
	if len(data) == 0 {
		return fail(code, message, nil)
	}
	return failData(code, message, data)
}

func tempSibling(name, tag string) (string, error) {
	suffix := make([]byte, 4)
	if _, err := rand.Read(suffix); err != nil {
		return "", err
	}
	dir, base := path.Split(name)
	tail := "." + tag + "-" + hex.EncodeToString(suffix)
	// The target can already fill a 255-byte filename component. Omit it
	// from the temporary name rather than splitting a UTF-8 character.
	if 1+len(base)+len(tail) > 255 {
		return dir + tail, nil
	}
	return dir + "." + base + tail, nil
}

func cleanupContext() (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.Background(), cleanupTimeout)
}

// A rename refused for one of these reasons would be refused again; only
// other failures (typically "destination exists") try the swap.
func retryableAsSwap(err error) bool {
	code, _ := classify(err, nil)
	switch code {
	case "denied", "auth", "timeout", "offline", "canceled", "fingerprint", "fingerprint-changed":
		return false
	}
	return true
}

// --- Remote backends through rclone -------------------------------------

// saveOptions adapt a remote save to what its backend can do.
type saveOptions struct {
	// swap replaces an existing file by renaming it aside first.
	swap bool
	// createTemp makes the empty temporary file before the upload, so the
	// text never sits in a file more open than the original.
	createTemp func(ctx context.Context, name string) error
	// finishTemp runs once the temporary file holds the text.
	finishTemp func(ctx context.Context, name string) error
	// createNew publishes a new file by a rename that doesn't replace.
	createNew func(ctx context.Context, temp, remote string) error
}

// currentObject finds what is at remote now and checks it against the
// save. It returns nil when nothing is there.
func currentObject(ctx context.Context, f fs.Fs, remote string, s *textSave) (fs.Object, error) {
	existing, err := f.NewObject(ctx, remote)
	if err != nil {
		existing = nil
		exists, _, isDir, statErr := objectInfo(ctx, f, remote)
		if statErr != nil {
			return nil, statErr
		}
		if isDir {
			return nil, &saveRefused{code: "other", message: "A folder with that name already exists here."}
		}
		if exists {
			return nil, err
		}
	}
	if existing != nil && s.createOnly {
		return nil, &saveRefused{code: "exists", message: "An item with that name already exists here."}
	}
	if s.expected != nil {
		if existing == nil {
			return nil, &saveRefused{code: "changed", data: map[string]any{"exists": false}}
		}
		if err := matchesExpected(ctx, existing, s); err != nil {
			return nil, err
		}
	}
	return existing, nil
}

func matchesExpected(ctx context.Context, obj fs.Object, s *textSave) error {
	current, err := readObject(ctx, obj, maxTextBytes)
	if err != nil {
		return err
	}
	if int64(len(current)) != s.expected.Size || digest(current) != s.expected.SHA256 {
		return changedRefusal(current, modTimeText(ctx, obj))
	}
	return nil
}

func saveRemote(ctx context.Context, f fs.Fs, remote string, s *textSave, opt saveOptions) (map[string]any, error) {
	if _, err := currentObject(ctx, f, remote, s); err != nil {
		return nil, err
	}
	method, leftover, err := putText(ctx, f, remote, s, opt)
	if err != nil {
		return nil, err
	}
	// Confirm the write before the app reports it as saved.
	saved, err := f.NewObject(ctx, remote)
	if err != nil {
		return nil, err
	}
	if saved.Size() >= 0 && saved.Size() != int64(len(s.data)) {
		return nil, errors.New("The saved size could not be confirmed.")
	}
	result := map[string]any{"size": int64(len(s.data)), "sha256": digest(s.data), "method": method}
	if mod := modTimeText(ctx, saved); mod != "" {
		result["modTime"] = mod
	}
	if leftover != "" {
		// Saved, but the replaced original could not be removed.
		result["leftover"] = leftover
	}
	return result, nil
}

// putText writes to a temporary name and renames it into place; see the
// file comment for each backend. leftover names a replaced original that
// is still on the server after a successful save.
func putText(ctx context.Context, f fs.Fs, remote string, s *textSave, opt saveOptions) (method, leftover string, err error) {
	move := f.Features().Move
	if move == nil {
		existing, err := currentObject(ctx, f, remote, s)
		if err != nil {
			return "", "", err
		}
		info := object.NewStaticObjectInfo(remote, time.Now(), int64(len(s.data)), true, nil, f)
		if existing != nil {
			return "direct", "", existing.Update(ctx, bytes.NewReader(s.data), info)
		}
		_, err = f.Put(ctx, bytes.NewReader(s.data), info)
		return "direct", "", err
	}
	tempName, err := tempSibling(remote, "wharf")
	if err != nil {
		return "", "", err
	}
	temp, err := uploadTemp(ctx, f, tempName, s.data, opt)
	if err != nil {
		return "", "", discard(f, tempName, err)
	}
	if saveHook != nil {
		saveHook(remote)
	}
	existing, err := currentObject(ctx, f, remote, s)
	if err != nil {
		return "", "", discard(f, tempName, err)
	}
	if existing == nil {
		if opt.createNew != nil {
			err = opt.createNew(ctx, tempName, remote)
		} else {
			_, err = move(ctx, temp, remote)
		}
		if err != nil {
			return "", "", discard(f, tempName, err)
		}
		return "rename", "", nil
	}
	if !opt.swap {
		if _, err = move(ctx, temp, remote); err == nil {
			return "rename", "", nil
		}
		cctx, cancel := cleanupContext()
		still, _, _, statErr := objectInfo(cctx, f, remote)
		cancel()
		if statErr != nil {
			// Unknown whether the original survived: keep the new text.
			return "", "", &tempRetained{temp: path.Base(tempName), err: err}
		}
		if !still {
			// The server dropped the original while refusing the rename.
			return "", "", &partialSave{temp: path.Base(tempName), err: err}
		}
		if !retryableAsSwap(err) {
			return "", "", discard(f, tempName, err)
		}
	}
	return swapIn(ctx, f, remote, existing, temp, tempName, s, opt)
}

func uploadTemp(ctx context.Context, f fs.Fs, tempName string, data []byte, opt saveOptions) (fs.Object, error) {
	info := object.NewStaticObjectInfo(tempName, time.Now(), int64(len(data)), true, nil, f)
	var temp fs.Object
	var err error
	if opt.createTemp != nil {
		if err = opt.createTemp(ctx, tempName); err != nil {
			return nil, err
		}
		if temp, err = f.NewObject(ctx, tempName); err != nil {
			return nil, err
		}
		// Writing into the file keeps the mode it was created with.
		if err = temp.Update(ctx, bytes.NewReader(data), info); err != nil {
			return nil, err
		}
	} else if temp, err = f.Put(ctx, bytes.NewReader(data), info); err != nil {
		return nil, err
	}
	if temp.Size() >= 0 && temp.Size() != int64(len(data)) {
		return nil, errors.New("The written size could not be confirmed.")
	}
	if opt.finishTemp != nil {
		if err = opt.finishTemp(ctx, tempName); err != nil {
			return nil, err
		}
	}
	return temp, nil
}

// swapIn moves the original aside, checks it is still the expected version,
// moves the new text in, and only then removes the original.
func swapIn(ctx context.Context, f fs.Fs, remote string, existing, temp fs.Object, tempName string, s *textSave, opt saveOptions) (string, string, error) {
	move := f.Features().Move
	// place moves obj to an empty name and never replaces what is there:
	// another client may have created the name since the original moved
	// aside. createNew is a rename the server refuses onto a taken name;
	// otherwise the name is checked first, which leaves a moment between
	// the check and the rename (SMB itself refuses a taken name).
	place := func(ctx context.Context, obj fs.Object, target string) error {
		if opt.createNew != nil {
			return opt.createNew(ctx, obj.Remote(), target)
		}
		taken, _, _, err := objectInfo(ctx, f, target)
		if err != nil {
			return err
		}
		if taken {
			return &saveRefused{code: "exists", message: "An item with that name already exists here."}
		}
		_, err = move(ctx, obj, target)
		return err
	}
	backupName, err := tempSibling(remote, "wharf-original")
	if err != nil {
		return "", "", discard(f, tempName, err)
	}
	backup, err := move(ctx, existing, backupName)
	if err != nil {
		cctx, cancel := cleanupContext()
		defer cancel()
		if moved, findErr := f.NewObject(cctx, backupName); findErr == nil {
			if restoreErr := place(cctx, moved, remote); restoreErr == nil {
				return "", "", discard(f, tempName, err)
			}
			return "", "", &partialSave{temp: path.Base(tempName), backup: path.Base(backupName), err: err}
		}
		if still, _, _, statErr := objectInfo(cctx, f, remote); statErr == nil && still {
			return "", "", discard(f, tempName, err)
		}
		return "", "", &tempRetained{temp: path.Base(tempName), err: err}
	}
	// What was renamed aside is what this save replaces; it must still be
	// the version the editor opened.
	if s.expected != nil {
		if checkErr := matchesExpected(ctx, backup, s); checkErr != nil {
			cctx, cancel := cleanupContext()
			defer cancel()
			if restoreErr := place(cctx, backup, remote); restoreErr != nil {
				return "", "", &partialSave{temp: path.Base(tempName), backup: path.Base(backupName), err: restoreErr}
			}
			return "", "", discard(f, tempName, checkErr)
		}
	}
	if err = place(ctx, temp, remote); err != nil {
		cctx, cancel := cleanupContext()
		defer cancel()
		if restoreErr := place(cctx, backup, remote); restoreErr != nil {
			return "", "", &partialSave{temp: path.Base(tempName), backup: path.Base(backupName), err: err}
		}
		return "", "", discard(f, tempName, err)
	}
	cctx, cancel := cleanupContext()
	defer cancel()
	if err = backup.Remove(cctx); err != nil {
		return "backup-rename", path.Base(backupName), nil
	}
	return "backup-rename", "", nil
}

// discard removes a temporary copy with a fresh deadline (the save's own
// may have expired). If it can't, the error names the file left behind.
func discard(f fs.Fs, tempName string, cause error) error {
	ctx, cancel := cleanupContext()
	defer cancel()
	obj, err := f.NewObject(ctx, tempName)
	if err == nil {
		err = obj.Remove(ctx)
	}
	if err == nil {
		return cause
	}
	if exists, _, _, statErr := objectInfo(ctx, f, tempName); statErr == nil && !exists {
		return cause
	}
	return &tempRetained{temp: path.Base(tempName), err: cause}
}

// --- SFTP ----------------------------------------------------------------

// sftpSaveOptions opens a second SFTP session for what rclone's backend
// can't do: read and set a file's mode, ask for posix-rename, and publish a
// new file with a plain SFTP rename (which servers such as OpenSSH refuse
// when the name is taken).
func sftpSaveOptions(ctx context.Context, sp spec, remote string) (saveOptions, func(), error) {
	client, closeFn, err := dialSFTP(ctx, sp)
	if err != nil {
		return saveOptions{}, nil, err
	}
	root := strings.Trim(sp.Root, "/")
	if root == "" {
		root = "."
	}
	absRoot, err := client.RealPath(root)
	if err != nil {
		cwd, cwdErr := client.Getwd()
		if cwdErr != nil {
			closeFn()
			return saveOptions{}, nil, err
		}
		absRoot = path.Join(cwd, root)
	}
	full := func(name string) string { return path.Join(absRoot, name) }
	_, posix := client.HasExtension("posix-rename@openssh.com")
	opt := saveOptions{
		swap:      !posix,
		createNew: func(_ context.Context, temp, target string) error { return client.Rename(full(temp), full(target)) },
	}
	info, statErr := client.Lstat(full(remote))
	if statErr != nil && !os.IsNotExist(statErr) {
		closeFn()
		return saveOptions{}, nil, statErr
	}
	if info == nil {
		// A new file takes the server's default mode, as an upload would.
		return opt, closeFn, nil
	}
	if !info.Mode().IsRegular() {
		closeFn()
		return saveOptions{}, nil, errors.New("Wharf can only save over a regular file.")
	}
	opt.createTemp, opt.finishTemp = keepMode(sftpModes{client: client, full: full}, info.Mode())
	return opt, closeFn, nil
}

// modeFiles is what keepMode needs from a server: exclusive create,
// chmod and stat by name.
type modeFiles interface {
	create(name string) error
	chmod(name string, mode os.FileMode) error
	lstat(name string) (os.FileInfo, error)
}

type sftpModes struct {
	client *sftp.Client
	full   func(string) string
}

func (m sftpModes) create(name string) error {
	file, err := m.client.OpenFile(m.full(name), os.O_WRONLY|os.O_CREATE|os.O_EXCL)
	if err != nil {
		return err
	}
	return file.Close()
}

func (m sftpModes) chmod(name string, mode os.FileMode) error {
	return m.client.Chmod(m.full(name), mode)
}

func (m sftpModes) lstat(name string) (os.FileInfo, error) { return m.client.Lstat(m.full(name)) }

const modeBits = os.ModePerm | os.ModeSetuid | os.ModeSetgid | os.ModeSticky

// keepMode gives a replacement the original's mode. The temporary file is
// created empty and made private before any text is written; if the server
// leaves it open to anyone the original doesn't allow, the save is refused
// before the upload. Without chmod, the finished file is accepted only when
// it is no more open than the original and keeps its execute bits.
func keepMode(m modeFiles, original os.FileMode) (createTemp, finishTemp func(context.Context, string) error) {
	mode := original & modeBits
	refused := errors.New("Wharf couldn't keep this file's permissions.")
	createTemp = func(_ context.Context, name string) error {
		if err := m.create(name); err != nil {
			return err
		}
		_ = m.chmod(name, 0o600)
		info, err := m.lstat(name)
		if err != nil {
			return err
		}
		if info.Mode()&0o077&^mode != 0 {
			return refused
		}
		return nil
	}
	finishTemp = func(_ context.Context, name string) error {
		if err := m.chmod(name, mode); err == nil {
			return nil
		}
		info, err := m.lstat(name)
		if err != nil {
			return refused
		}
		have := info.Mode() & modeBits
		if have&0o077&^mode != 0 || mode&0o111&^have != 0 {
			return refused
		}
		return nil
	}
	return createTemp, finishTemp
}

func dialSFTP(ctx context.Context, sp spec) (*sftp.Client, func(), error) {
	want, _, _, _, err := ssh.ParseAuthorizedKey([]byte(sp.HostKey))
	if err != nil {
		return nil, nil, errFingerprintRequired
	}
	var auth []ssh.AuthMethod
	if sp.KeyPEM != "" {
		pem := []byte(strings.ReplaceAll(sp.KeyPEM, "\r\n", "\n"))
		var signer ssh.Signer
		if sp.KeyPass != "" {
			signer, err = ssh.ParsePrivateKeyWithPassphrase(pem, []byte(sp.KeyPass))
		} else {
			signer, err = ssh.ParsePrivateKey(pem)
		}
		if err != nil {
			return nil, nil, err
		}
		auth = append(auth, ssh.PublicKeys(signer))
	}
	if sp.Pass != "" {
		pass := sp.Pass
		auth = append(auth, ssh.Password(pass), ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
			answers := make([]string, len(questions))
			for i := range answers {
				answers[i] = pass
			}
			return answers, nil
		}))
	}
	algorithms := []string{want.Type()}
	if want.Type() == ssh.KeyAlgoRSA {
		algorithms = []string{ssh.KeyAlgoRSASHA512, ssh.KeyAlgoRSASHA256, ssh.KeyAlgoRSA}
	}
	port := sp.Port
	if port == "" {
		port = "22"
	}
	address := net.JoinHostPort(sp.Host, port)
	config := &ssh.ClientConfig{
		User:              sp.User,
		Auth:              auth,
		HostKeyAlgorithms: algorithms,
		Timeout:           30 * time.Second,
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			if bytes.Equal(key.Marshal(), want.Marshal()) {
				return nil
			}
			return errors.New("host key mismatch")
		},
	}
	conn, err := (&net.Dialer{Timeout: 30 * time.Second}).DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, nil, err
	}
	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	sshConn, chans, reqs, err := ssh.NewClientConn(conn, address, config)
	if err != nil {
		conn.Close()
		return nil, nil, err
	}
	sshClient := ssh.NewClient(sshConn, chans, reqs)
	client, err := sftp.NewClient(sshClient)
	if err != nil {
		sshClient.Close()
		return nil, nil, err
	}
	return client, func() { client.Close(); sshClient.Close() }, nil
}

// --- Local files ---------------------------------------------------------

// localCurrent is currentObject for a local path.
func localCurrent(target string, s *textSave) (os.FileInfo, error) {
	info, err := os.Lstat(target)
	if errors.Is(err, os.ErrNotExist) {
		info = nil
	} else if err != nil {
		return nil, err
	}
	if info != nil && info.IsDir() {
		return nil, &saveRefused{code: "other", message: "A folder with that name already exists here."}
	}
	if info != nil && !info.Mode().IsRegular() {
		return nil, &saveRefused{code: "other", message: "Wharf can only save over a regular file."}
	}
	if info != nil && s.createOnly {
		return nil, &saveRefused{code: "exists", message: "An item with that name already exists here."}
	}
	if s.expected != nil {
		if info == nil {
			return nil, &saveRefused{code: "changed", data: map[string]any{"exists": false}}
		}
		file, err := os.Open(target)
		if err != nil {
			return nil, err
		}
		current, err := io.ReadAll(io.LimitReader(file, maxTextBytes+1))
		file.Close()
		if err != nil {
			return nil, err
		}
		if int64(len(current)) != s.expected.Size || digest(current) != s.expected.SHA256 {
			return nil, changedRefusal(current, info.ModTime().UTC().Format(time.RFC3339Nano))
		}
	}
	return info, nil
}

func saveLocal(target string, s *textSave) (map[string]any, error) {
	original, err := localCurrent(target, s)
	if err != nil {
		return nil, err
	}
	// Renaming over a file needs only the folder's permission; the file's
	// own read-only flag must still be honoured.
	if original != nil && syscall.Access(target, 2) != nil {
		return nil, &saveRefused{code: "denied", message: "You don't have permission to change this file."}
	}
	tempPath, err := tempSibling(filepath.ToSlash(target), "wharf")
	if err != nil {
		return nil, err
	}
	tempPath = filepath.FromSlash(tempPath)
	// A replacement starts private and takes the original's mode once
	// written; a new file gets the usual default.
	perm := os.FileMode(0o666)
	if original != nil {
		perm = 0o600
	}
	file, err := os.OpenFile(tempPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, perm)
	if err != nil {
		return nil, err
	}
	closed := false
	var stage localFile
	abandon := func(cause error) error {
		if !closed {
			file.Close()
		}
		if stage.name != "" {
			if now, _ := inspectLocal(tempPath); !now.sameInode(stage) {
				return cause // the name is gone or no longer belongs to this save
			}
		}
		if removeErr := os.Remove(tempPath); removeErr != nil && !errors.Is(removeErr, os.ErrNotExist) {
			return &tempRetained{temp: filepath.Base(tempPath), err: cause}
		}
		return cause
	}
	if _, err = file.Write(s.data); err != nil {
		return nil, abandon(err)
	}
	if err = file.Sync(); err != nil {
		return nil, abandon(err)
	}
	if original != nil {
		if err = keepOwnerAndMode(file, original); err != nil {
			return nil, abandon(err)
		}
	}
	closed = true
	if err = file.Close(); err != nil {
		return nil, abandon(err)
	}
	stage, err = inspectLocal(tempPath)
	if err != nil || stage.size != int64(len(s.data)) {
		return nil, abandon(errors.New("The written size could not be confirmed."))
	}
	if saveHook != nil {
		saveHook(target)
	}
	// Confirm the private copy, not just the size of the file after
	// replacing the original. Never publish a damaged draft.
	written, err := stage.digest(context.Background(), errVerifyTransfer)
	if err != nil || written != digest(s.data) {
		return nil, abandon(errors.New("Wharf couldn't verify the text before saving."))
	}
	current, err := localCurrent(target, s)
	if err != nil {
		return nil, abandon(err)
	}
	if err := stage.check(errVerifyTransfer); err != nil {
		return nil, abandon(errors.New("Wharf couldn't verify the text before saving."))
	}
	method := "rename"
	leftover := ""
	if current == nil {
		// A hard link fails if anything has taken the name meanwhile.
		method = "link"
		err = os.Link(tempPath, target)
		if errors.Is(err, os.ErrExist) {
			return nil, abandon(&saveRefused{code: "exists", message: "An item with that name already exists here."})
		}
		if err == nil {
			if removeErr := os.Remove(tempPath); removeErr != nil {
				leftover = filepath.Base(tempPath)
			}
		} else {
			// No hard links on this volume. Still require a conditional commit.
			method = "rename"
			err = renameLocalNew(tempPath, target)
			if errors.Is(err, os.ErrExist) {
				return nil, abandon(&saveRefused{code: "exists", message: "An item with that name already exists here."})
			}
		}
	} else {
		err = os.Rename(tempPath, target)
	}
	if err != nil {
		return nil, abandon(err)
	}
	saved, err := os.Stat(target)
	if err != nil {
		return nil, err
	}
	if saved.Size() != int64(len(s.data)) {
		return nil, errors.New("The saved size could not be confirmed.")
	}
	result := map[string]any{"size": int64(len(s.data)), "sha256": digest(s.data), "method": method}
	if mod := saved.ModTime(); !mod.IsZero() && mod.Year() > 1971 {
		result["modTime"] = mod.UTC().Format(time.RFC3339Nano)
	}
	if leftover != "" {
		// Saved, but the temporary name could not be removed.
		result["leftover"] = leftover
	}
	return result, nil
}

// keepOwnerAndMode gives the replacement the original's owner and mode.
// Owner first: changing it can clear set-id bits.
func keepOwnerAndMode(file *os.File, original os.FileInfo) error {
	if want, ok := original.Sys().(*syscall.Stat_t); ok {
		if info, err := file.Stat(); err == nil {
			if have, ok := info.Sys().(*syscall.Stat_t); ok && (have.Uid != want.Uid || have.Gid != want.Gid) {
				if err := file.Chown(int(want.Uid), int(want.Gid)); err != nil {
					return &saveRefused{code: "other", message: "Wharf couldn't keep this file's owner."}
				}
			}
		}
	}
	mode := original.Mode() & (os.ModePerm | os.ModeSetuid | os.ModeSetgid | os.ModeSticky)
	if err := file.Chmod(mode); err != nil {
		return &saveRefused{code: "other", message: "Wharf couldn't keep this file's permissions."}
	}
	return nil
}
