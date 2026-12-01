/* Camera raw decoding for codecs/raw.zig, through LibRaw's thread-safe
 * library: demosaiced, in the camera's white balance, linear, 16-bit, in
 * Rec. 2020 primaries, turned upright. Its settings live in a large struct,
 * set here in C rather than mirrored in Zig. */

#include <string.h>

#include <libraw.h>

/* LibRaw's output_color for Rec. 2020 (0 raw, 1 sRGB, 2 Adobe RGB,
 * 3 Wide Gamut, 4 ProPhoto, 5 XYZ, 6 ACES, 7 DCI-P3 D65, 8 Rec. 2020). */
#define CODEC_RAW_REC2020 8

struct cerealgrain_codec_raw {
    libraw_processed_image_t* image;
    const unsigned short* pixels;
    int width;
    int height;
    int colors;
    /* LibRaw's error code on failure. */
    int error;
};

/* Decodes the raw at `path` at half size when that still gives a long side
 * of `long_side` (0 for full size), with `output_color` (CODEC_RAW_REC2020
 * but in tests). 0 on success; on failure, out->error holds LibRaw's code. */
int cerealgrain_codec_raw_decode(const char* path, int long_side, int output_color, struct cerealgrain_codec_raw* out) {
    memset(out, 0, sizeof(*out));
    libraw_data_t* raw = libraw_init(0);
    if (raw == NULL) {
        out->error = LIBRAW_UNSUFFICIENT_MEMORY;
        return -1;
    }
    raw->params.output_color = output_color > 0 ? output_color : CODEC_RAW_REC2020;
    raw->params.output_bps = 16;
    /* Linear: no gamma, no automatic brightening, so 65535 is the sensor's
     * clipping point after white balance. */
    raw->params.gamm[0] = 1.0;
    raw->params.gamm[1] = 1.0;
    raw->params.no_auto_bright = 1;
    raw->params.use_camera_wb = 1;
    /* Clip highlights to white rather than letting clipped channels tint. */
    raw->params.highlight = 0;

    int status = libraw_open_file(raw, path);
    if (status == LIBRAW_SUCCESS && long_side > 0) {
        int full = raw->sizes.width > raw->sizes.height ? raw->sizes.width : raw->sizes.height;
        raw->params.half_size = full / 2 >= long_side;
    }
    if (status == LIBRAW_SUCCESS) status = libraw_unpack(raw);
    if (status == LIBRAW_SUCCESS) status = libraw_dcraw_process(raw);
    libraw_processed_image_t* image = NULL;
    if (status == LIBRAW_SUCCESS) image = libraw_dcraw_make_mem_image(raw, &status);
    libraw_close(raw);
    if (status != LIBRAW_SUCCESS || image == NULL) {
        if (image != NULL) libraw_dcraw_clear_mem(image);
        out->error = status;
        return -1;
    }
    if (image->type != LIBRAW_IMAGE_BITMAP || image->bits != 16 || (image->colors != 1 && image->colors != 3)) {
        libraw_dcraw_clear_mem(image);
        out->error = LIBRAW_UNSUPPORTED_THUMBNAIL;
        return -2;
    }
    out->image = image;
    out->pixels = (const unsigned short*)image->data;
    out->width = image->width;
    out->height = image->height;
    out->colors = image->colors;
    return 0;
}

void cerealgrain_codec_raw_free(struct cerealgrain_codec_raw* decoded) {
    if (decoded->image != NULL) libraw_dcraw_clear_mem(decoded->image);
    decoded->image = NULL;
}

const char* cerealgrain_codec_raw_message(int error) {
    return libraw_strerror(error);
}
