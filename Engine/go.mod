// Build control for the pinned rclone checkout prepared by build-library.sh.
// Requirements/replacements are injected into that checkout before compilation.
module wharf.engine.dependencies

go 1.25.0

require github.com/cloudsoda/go-smb2 v0.0.0-20260918041005-0c5d69b69701

replace github.com/cloudsoda/go-smb2 => ./third_party/go-smb2
