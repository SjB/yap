package codemode

import (
	"encoding/base64"
	"fmt"
	"net/http"
	"strings"
	"unicode"

	"github.com/dop251/goja"
)

const (
	maxCodemodeImages     = 4
	maxCodemodeImageBytes = 5 << 20 // total decoded bytes per script
)

// Images collects bounded inline image output from one script.
type Images struct {
	URLs         []string
	decodedBytes int
}

// BindImages installs the image(value) output helper.
func BindImages(vm *goja.Runtime, out *Images) error {
	return vm.Set("image", func(call goja.FunctionCall) goja.Value {
		if len(out.URLs) >= maxCodemodeImages {
			panic(vm.NewTypeError("image output is limited to four images per script"))
		}
		v := call.Argument(0)
		var source string
		if goja.IsString(v) {
			source = v.String()
		} else if obj, ok := v.(*goja.Object); ok && obj.ClassName() != "Array" {
			if url := obj.Get("image_url"); url != nil && !goja.IsUndefined(url) {
				if !goja.IsString(url) {
					panic(vm.NewTypeError("image_url must be a string"))
				}
				source = url.String()
			} else if kind := obj.Get("type"); kind != nil && goja.IsString(kind) && kind.String() == "image" {
				data := obj.Get("data")
				if data == nil || !goja.IsString(data) {
					panic(vm.NewTypeError("image block data must be a string"))
				}
				source = data.String()
				if !strings.EqualFold(imagePrefix(source, 5), "data:") {
					source = "data:;base64," + source
				}
			}
		}
		url, size, err := imageDataURL(source, maxCodemodeImageBytes-out.decodedBytes)
		if err != nil {
			panic(vm.NewTypeError(err.Error()))
		}
		out.URLs = append(out.URLs, url)
		out.decodedBytes += size
		return goja.Undefined()
	})
}

func imagePrefix(s string, n int) string { return s[:min(len(s), n)] }

func imageDataURL(source string, remaining int) (string, int, error) {
	if len(source) > base64.StdEncoding.EncodedLen(maxCodemodeImageBytes)+(64<<10) {
		return "", 0, fmt.Errorf("image output exceeds the 5 MiB decoded limit per script")
	}
	header, encoded, found := strings.Cut(source, ",")
	if !found || !strings.EqualFold(imagePrefix(header, 5), "data:") {
		return "", 0, fmt.Errorf("image expects a base64 data URI, {image_url}, or an image block; remote URLs and paths are not supported")
	}
	_, params, _ := strings.Cut(header, ";")
	base64Param := false
	for p := range strings.SplitSeq(params, ";") {
		base64Param = base64Param || strings.EqualFold(p, "base64")
	}
	if !base64Param {
		return "", 0, fmt.Errorf("image data URI must be base64 encoded")
	}
	encoded = strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) || r == '\uFEFF' {
			return -1
		}
		return r
	}, encoded)
	if len(encoded) == 0 || len(encoded)%4 != 0 {
		return "", 0, fmt.Errorf("invalid base64 image data")
	}
	if len(encoded) > base64.StdEncoding.EncodedLen(remaining) {
		return "", 0, fmt.Errorf("image output exceeds the 5 MiB decoded limit per script")
	}
	data, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return "", 0, fmt.Errorf("invalid base64 image data")
	}
	if len(data) > remaining {
		return "", 0, fmt.Errorf("image output exceeds the 5 MiB decoded limit per script")
	}
	// Ignore the declared MIME type; PiG also detects the type from the bytes.
	mime := http.DetectContentType(data)
	switch mime {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		if mime == "image/jpeg" && len(data) > 3 && data[3] == 0xf7 {
			return "", 0, fmt.Errorf("JPEG-LS is not supported")
		}
	default:
		return "", 0, fmt.Errorf("image output must be PNG, JPEG, GIF, or WebP")
	}
	return "data:" + mime + ";base64," + encoded, len(data), nil
}
