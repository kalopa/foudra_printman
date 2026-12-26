//
// Copyright (c) 2026, Kalopa Robotics Limited.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

package farm

import (
	"bufio"
	"bytes"
	"compress/flate"
	"compress/zlib"
	"encoding/binary"
	"encoding/json"
	"io"
	"os"
	"regexp"
	"strconv"
	"strings"
)

// What the slicer wrote into the file is everything a sidecar said:
// PrusaSlicer records the time estimate, the filament in grams and type,
// and one objects_info entry per copy on the bed. A file fetched from
// the MRP has no sidecar, so this is where those come from; a sidecar
// beside a local file still wins.

// sidecarFromGCode reads a .bgcode's printer metadata block, or a text
// G-code's "; key = value" comments. Anything it can't read is left
// zero: one per bed, a duration the window treats as fitting.
func sidecarFromGCode(path string) Sidecar {
	var meta map[string]string
	if strings.HasSuffix(path, ".bgcode") {
		meta = bgcodeMetadata(path)
	} else if strings.HasSuffix(path, ".gcode") {
		meta = gcodeComments(path)
	}
	var s Sidecar
	if meta == nil {
		return s
	}
	s.EstSeconds = durationSeconds(meta["estimated printing time (normal mode)"])
	s.FilamentG, _ = strconv.ParseFloat(meta["filament used [g]"], 64)
	s.Material = meta["filament_type"]
	var oi struct {
		Objects []json.RawMessage `json:"objects"`
	}
	if json.Unmarshal([]byte(meta["objects_info"]), &oi) == nil && len(oi.Objects) > 0 {
		s.PerBed = json.Number(strconv.Itoa(len(oi.Objects)))
	}
	return s
}

var durationPart = regexp.MustCompile(`(\d+)\s*([dhms])`)

// durationSeconds reads PrusaSlicer's "1d 2h 25m 24s".
func durationSeconds(s string) int {
	unit := map[string]int{"d": 86400, "h": 3600, "m": 60, "s": 1}
	total := 0
	for _, m := range durationPart.FindAllStringSubmatch(s, -1) {
		n, _ := strconv.Atoi(m[1])
		total += n * unit[m[2]]
	}
	return total
}

// Prusa's binary G-code (libbgcode's specification): a 10-byte header,
// "GCDE", a version and a checksum type, then blocks. Each block has a
// type, a compression and its size (and its compressed size when
// compressed), parameters, the data and, with CRC32, a 4-byte checksum.
// The printer metadata block comes before the G-code; the MRP reads the
// printer model from the same place.
const (
	bgBlockGcode           = 1
	bgBlockPrinterMetadata = 3
	bgBlockThumbnail       = 5
	bgCompressNone         = 0
	bgCompressDeflate      = 1
	// The metadata and thumbnails are in the first few hundred KB.
	bgHeadBytes = 4 << 20
	maxMetadata = 1 << 20
)

func bgcodeMetadata(path string) map[string]string {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	data, _ := io.ReadAll(io.LimitReader(f, bgHeadBytes))
	if len(data) < 10 || string(data[:4]) != "GCDE" {
		return nil
	}
	le := binary.LittleEndian
	checksum := 0
	if le.Uint16(data[8:10]) == 1 {
		checksum = 4
	}
	for p := 10; p+8 <= len(data); {
		typ, compression, size := le.Uint16(data[p:]), le.Uint16(data[p+2:]), int(le.Uint32(data[p+4:]))
		p += 8
		stored := size
		if compression != bgCompressNone {
			if p+4 > len(data) {
				return nil
			}
			stored = int(le.Uint32(data[p:]))
			p += 4
		}
		if typ == bgBlockThumbnail {
			p += 6 // format, width, height
		} else {
			p += 2 // encoding
		}
		if stored < 0 || p+stored > len(data) {
			return nil
		}
		switch typ {
		case bgBlockPrinterMetadata:
			return iniLines(inflate(compression, data[p:p+stored], size))
		case bgBlockGcode:
			return nil
		}
		p += stored + checksum
	}
	return nil
}

func inflate(compression uint16, data []byte, size int) []byte {
	switch {
	case size > maxMetadata:
		return nil
	case compression == bgCompressNone:
		return data
	case compression != bgCompressDeflate:
		return nil // heatshrink: PrusaSlicer never uses it for metadata
	}
	var r io.Reader
	if z, err := zlib.NewReader(bytes.NewReader(data)); err == nil {
		r = z
	} else {
		r = flate.NewReader(bytes.NewReader(data))
	}
	out, err := io.ReadAll(io.LimitReader(r, maxMetadata))
	if err != nil {
		return nil
	}
	return out
}

func iniLines(b []byte) map[string]string {
	out := map[string]string{}
	sc := bufio.NewScanner(bytes.NewReader(b))
	sc.Buffer(make([]byte, 64<<10), maxMetadata)
	for sc.Scan() {
		if k, v, ok := strings.Cut(sc.Text(), "="); ok {
			out[strings.TrimSpace(k)] = strings.TrimSpace(v)
		}
	}
	return out
}

// gcodeComments reads "; key = value" lines from a text G-code.
// PrusaSlicer puts the estimates and the settings at the end, so the
// whole file is read, a line at a time.
func gcodeComments(path string) map[string]string {
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()
	out := map[string]string{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), maxMetadata)
	for sc.Scan() {
		line := sc.Text()
		if !strings.HasPrefix(line, "; ") {
			continue
		}
		if k, v, ok := strings.Cut(line[2:], " = "); ok {
			k = strings.TrimSpace(k)
			if _, seen := out[k]; !seen {
				out[k] = strings.TrimSpace(v)
			}
		}
	}
	return out
}
