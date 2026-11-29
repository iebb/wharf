// Build control for the pinned rclone checkout prepared by build-library.sh.
// Requirements/replacements are injected into that checkout before compilation.
module wharf.engine.dependencies

go 1.25.0

require (
	github.com/cloudsoda/go-smb2 v0.0.0-20260918041005-0c5d69b69701
	github.com/emersion/go-imap/v2 v2.0.0-beta.8
	github.com/emersion/go-message v0.18.2 // indirect
	github.com/emersion/go-sasl v0.0.0-20241020182733-b788ff22d5a6 // indirect
)

replace github.com/cloudsoda/go-smb2 => ./third_party/go-smb2
