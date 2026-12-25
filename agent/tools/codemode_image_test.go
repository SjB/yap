package tools

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	"image/png"
	"strings"
	"testing"
)

func TestCodemodeImageOutput(t *testing.T) {
	enableCodemode(t)
	var buf bytes.Buffer
	if err := png.Encode(&buf, image.NewRGBA(image.Rect(0, 0, 2, 3))); err != nil {
		t.Fatal(err)
	}
	data := base64.StdEncoding.EncodeToString(buf.Bytes())
	url := "data:image/png;base64," + data
	var output codemodeOutput
	text, err := executeCodemode(t.Context(), fmt.Sprintf(`
		image(%q);
		image({image_url: %q});
		image({type:"image", data:%q, mimeType:"image/jpeg"});
		text("before failure");
		throw new Error("oops");
	`, url, "data:application/octet-stream;base64,"+data[:12]+"\n"+data[12:], data), &output)
	if err == nil || !strings.Contains(err.Error(), "oops") || text != "before failure" || len(output.images.URLs) != 3 {
		t.Fatalf("expected partial text and three images, got %q, %v, %d images", text, err, len(output.images.URLs))
	}
	for _, got := range output.images.URLs {
		if got != url {
			t.Fatalf("unexpected data URI: %s", got)
		}
	}
	var bounded codemodeOutput
	got, err := executeCodemode(t.Context(), fmt.Sprintf(`
		for (let i = 0; i < 4; i++) image(%q);
		try { image(%q); } catch (e) { return e instanceof TypeError; }
	`, url, url), &bounded)
	if err != nil || got != "true" || len(bounded.images.URLs) != 4 {
		t.Fatalf("image count limit: %q, %v, %d images", got, err, len(bounded.images.URLs))
	}
}

func TestCodemodeImageRejectsUnsupportedInputs(t *testing.T) {
	enableCodemode(t)
	for _, input := range []string{
		`"https://example.invalid/image.png"`,
		`"file:///tmp/photo.png"`,
		`"data:image/png,not_base64"`,
		`"data:image/png;base64,!!!!"`,
		`"data:image/png;base64,SGVsbG8="`,
		`{type: "text", data: "text"}`,
		`{image_url: 123}`,
	} {
		output := &codemodeOutput{}
		got, err := executeCodemode(t.Context(), `try { image(`+input+`); } catch (e) { return e instanceof TypeError; }`, output)
		if err != nil || got != "true" || len(output.images.URLs) != 0 {
			t.Errorf("image(%s): expected TypeError and no output, got %q, %v", input, got, err)
		}
	}
}
