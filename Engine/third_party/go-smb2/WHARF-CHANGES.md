# Wharf local modifications

Based on `github.com/cloudsoda/go-smb2` at the exact pinned module version
`v0.0.0-20260918041005-0c5d69b69701` (commit prefix `0c5d69b69701`).
`WHARF-UPSTREAM.json` records the upstream source archive and original file
SHA-256 checksums. The root BSD-2-Clause LICENSE and all source-level notices
remain intact; additional embedded BSD terms are retained in their source files.

On 2026-11-24 Wharf removed the dependency on `github.com/cloudsoda/sddl`:

- Removed `SecurityDescriptorEncoder` and typed Share/File `SecurityInfo` and
  `SetSecurityInfo` methods from `client.go`.
- Removed `Share.ReadDirPlus`, `File.ReaddirPlus`, and `DirEntryPlus`, which
  parse typed security descriptors and are unused by rclone's SMB backend.
- Removed the now-unused imports, SDDL requirement, and SDDL checksum entries.
- Removed `readdirplus_test.go` and `TestReaddirPlus` from `smb2_test.go`, which
  exclusively exercise the removed API. Other upstream tests are retained.

The ordinary SMB transport, authentication, share/file operations, directory
listing, stat, read/write, rename, deletion, and raw security descriptor methods
remain. This fork does not provide the removed typed ACL conversion APIs.
No code from the SDDL library was copied or reimplemented. The library is not
shipped as a dependency of this fork.

`Engine/go.mod` selects this local fork. `Engine/build-library.sh` injects that
replacement into the pinned rclone build checkout and hashes the fork and build
control files to invalidate cached engine archives when they change.
