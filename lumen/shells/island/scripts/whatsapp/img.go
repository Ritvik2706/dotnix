package main

// Pictures made small in-process (previews, a quote's square): decoding and scaling here costs a
// fraction of starting an ffmpeg for each. ffmpeg stays for what only it can read (a video's frame).

import (
	"image"
	"image/jpeg"
	_ "image/png"
	"os"

	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

// A picture to a JPEG at most `side` on its longer side; `square`: cut to its middle square first.
func shrinkTo(src, dst string, side int, square bool) error {
	f, err := os.Open(src)
	if err != nil {
		return err
	}
	img, _, err := image.Decode(f)
	f.Close()
	if err != nil {
		return err
	}
	b := img.Bounds()
	if square {
		s := min(b.Dx(), b.Dy())
		x0, y0 := b.Min.X+(b.Dx()-s)/2, b.Min.Y+(b.Dy()-s)/2
		b = image.Rect(x0, y0, x0+s, y0+s)
	}
	w, h := b.Dx(), b.Dy()
	if w > side || h > side {
		if w >= h {
			w, h = side, max(1, h*side/w)
		} else {
			w, h = max(1, w*side/h), side
		}
	}
	out := image.NewRGBA(image.Rect(0, 0, w, h))
	xdraw.ApproxBiLinear.Scale(out, out.Bounds(), img, b, xdraw.Src, nil)
	tmp := dst + ".part"
	o, err := os.OpenFile(tmp, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return err
	}
	err = jpeg.Encode(o, out, &jpeg.Options{Quality: 85})
	o.Close()
	if err != nil {
		os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, dst)
}
