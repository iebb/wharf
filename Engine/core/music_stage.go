package engine

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"hash"
	"slices"
	"sort"

	"golang.org/x/sys/unix"
)

// One worker owns all disk operations. Extents are sorted, disjoint [lo, hi).
// Keep the hashes of bytes seen in transit independently of the staged file:
// sparse size, summed network bytes, and a digest of disk alone prove too little.
type musicExtent struct {
	lo, hi int64
	sum    hash.Hash
}

type musicStage struct {
	fd       int
	scratch  []byte
	extents  []musicExtent
	covered  int64
	snapshot []byte
	replay   *musicReplay
}

func (s *musicStage) store(block musicBlock, size int64) bool {
	pos, p := block.offset, block.data
	end := pos + int64(len(p))
	if pos < 0 || pos >= size || end > size || len(p) > len(s.scratch) {
		s.replay.note(proofBody)
		return false
	}
	i := sort.Search(len(s.extents), func(i int) bool { return s.extents[i].hi > pos })
	for pos < end {
		if i < len(s.extents) && s.extents[i].lo <= pos {
			// Repeated probes and overlapping seeks only count once. A lying
			// or reused validator must not paper over conflicting bytes.
			limit := min(end, s.extents[i].hi)
			buf := s.scratch[:limit-pos]
			n, err := unix.Pread(s.fd, buf, pos)
			// A temporary on-disk change must not legitimize a conflicting
			// duplicate, even if the first version returns before readback.
			if err != nil || n != len(buf) {
				s.replay.note(proofDisk)
				return false
			}
			if !bytes.Equal(buf, p[:n]) || (s.snapshot != nil && !bytes.Equal(s.snapshot[pos:limit], p[:n])) {
				s.replay.note(proofDigest)
				return false
			}
			pos, p = limit, p[n:]
			i++
			continue
		}
		limit := end
		if i < len(s.extents) {
			limit = min(limit, s.extents[i].lo)
		}
		if i == 0 || s.extents[i-1].hi != pos {
			if len(s.extents) >= 256 {
				s.replay.note(proofPressure)
				return false
			}
			s.extents = slices.Insert(s.extents, i, musicExtent{pos, pos, sha256.New()})
			i++
		}
		part := p[:limit-pos]
		n, err := unix.Pwrite(s.fd, part, pos)
		if err != nil || n != len(part) {
			s.replay.note(proofDisk)
			return false
		}
		if s.snapshot != nil {
			copy(s.snapshot[pos:limit], part)
		}
		s.extents[i-1].sum.Write(part)
		s.extents[i-1].hi = limit
		s.covered += int64(n)
		pos, p = limit, p[n:]
	}
	return true
}

func (s *musicStage) verify(ctx context.Context) string {
	return s.readback(ctx, false)
}

// On interruption, verify even sparse extents for damage before discarding
// the stage. Its digest is never published and its bytes never fill a hole.
func (s *musicStage) readback(ctx context.Context, partial bool) string {
	if ctx.Err() != nil {
		return ""
	}
	size := s.covered
	if partial && len(s.extents) != 0 {
		size = s.extents[len(s.extents)-1].hi
	}
	if !musicFileOK(s.fd, size) || unix.Fsync(s.fd) != nil {
		s.replay.note(proofDisk)
		return ""
	}
	// Close the writer, retaining a handle to exactly this inode for
	// readback. Never reopen a pathname (which could have been replaced).
	reader, err := unix.Dup(s.fd)
	if err != nil {
		s.replay.note(proofDisk)
		return ""
	}
	err = unix.Close(s.fd)
	s.fd = reader
	if err != nil {
		s.replay.note(proofDisk)
		return ""
	}
	whole := sha256.New()
	var pos int64
	for _, e := range s.extents {
		if partial {
			pos = e.lo
		}
		if e.lo != pos {
			s.replay.note(proofDigest)
			return ""
		}
		actual := sha256.New()
		for pos < e.hi {
			if ctx.Err() != nil {
				return ""
			}
			buf := s.scratch[:min(e.hi-pos, int64(len(s.scratch)))]
			n, err := unix.Pread(reader, buf, pos)
			// Bind late overlap checks to the same bytes as the whole-file digest.
			if err != nil || n != len(buf) {
				s.replay.note(proofDisk)
				return ""
			}
			if s.snapshot != nil && !bytes.Equal(buf, s.snapshot[pos:pos+int64(n)]) {
				s.replay.note(proofDigest)
				return ""
			}
			actual.Write(buf)
			whole.Write(buf)
			pos += int64(n)
		}
		if !bytes.Equal(actual.Sum(nil), e.sum.Sum(nil)) {
			s.replay.note(proofDigest)
			return ""
		}
	}
	if pos != size {
		s.replay.note(proofDigest)
		return ""
	}
	if !musicFileOK(reader, pos) {
		s.replay.note(proofDisk)
		return ""
	}
	s.fd = -1
	if unix.Close(reader) != nil {
		s.replay.note(proofDisk)
		return ""
	}
	if ctx.Err() != nil {
		return ""
	}
	return hex.EncodeToString(whole.Sum(nil))
}
