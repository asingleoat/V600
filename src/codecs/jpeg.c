/* JPEG decoding for codecs/jpeg.zig, through libjpeg-turbo. Buffers handed
 * back are malloc'd; the caller frees them with free(). */

#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <jpeglib.h>

struct codec_jpeg_error {
    struct jpeg_error_mgr pub;
    jmp_buf setjmp_buffer;
};

static void codec_jpeg_error_exit(j_common_ptr cinfo) {
    struct codec_jpeg_error* err = (struct codec_jpeg_error*)cinfo->err;
    longjmp(err->setjmp_buffer, 1);
}

/* Warnings (a truncated file, extraneous bytes) are not worth stderr. */
static void codec_jpeg_quiet(j_common_ptr cinfo) {
    (void)cinfo;
}

struct cerealgrain_codec_jpeg {
    unsigned char* rgb;
    int width;
    int height;
    unsigned char* icc;
    unsigned int icc_len;
    unsigned char* exif;
    unsigned int exif_len;
    /* JFIF: 1 dots per inch, 2 per centimetre, else no resolution. */
    int density_unit;
    int x_density;
};

/* Decodes the JPEG at `path` to 8-bit RGB, scaled down by 2, 4 or 8 while
 * the long side stays at least `long_side` (0 for full size); with
 * `header_only`, reads the profile and EXIF alone. 0 on success, -1 when the
 * file cannot be opened, -2 on a decoding error, -3 for colour spaces other
 * than YCbCr, RGB and greyscale, -4 when out of memory. */
int cerealgrain_codec_jpeg_decode(const char* path, int long_side, int header_only, struct cerealgrain_codec_jpeg* out) {
    memset(out, 0, sizeof(*out));
    FILE* volatile file = fopen(path, "rb");
    if (file == NULL) return -1;

    struct jpeg_decompress_struct cinfo;
    struct codec_jpeg_error jerr;
    unsigned char* volatile rgb = NULL;
    unsigned char* volatile icc = NULL;
    unsigned char* volatile exif = NULL;
    cinfo.err = jpeg_std_error(&jerr.pub);
    jerr.pub.error_exit = codec_jpeg_error_exit;
    jerr.pub.output_message = codec_jpeg_quiet;
    if (setjmp(jerr.setjmp_buffer)) {
        jpeg_destroy_decompress(&cinfo);
        fclose(file);
        free(rgb);
        free(icc);
        free(exif);
        return -2;
    }

    jpeg_create_decompress(&cinfo);
    jpeg_stdio_src(&cinfo, file);
    jpeg_save_markers(&cinfo, JPEG_APP0 + 1, 0xFFFF);
    jpeg_save_markers(&cinfo, JPEG_APP0 + 2, 0xFFFF);
    jpeg_read_header(&cinfo, TRUE);
    if (cinfo.jpeg_color_space != JCS_YCbCr && cinfo.jpeg_color_space != JCS_RGB &&
        cinfo.jpeg_color_space != JCS_GRAYSCALE) {
        jpeg_destroy_decompress(&cinfo);
        fclose(file);
        return -3;
    }

    JOCTET* icc_data = NULL;
    unsigned int icc_len = 0;
    if (jpeg_read_icc_profile(&cinfo, &icc_data, &icc_len)) {
        icc = icc_data;
        out->icc_len = icc_len;
    }
    for (jpeg_saved_marker_ptr marker = cinfo.marker_list; marker != NULL; marker = marker->next) {
        if (marker->marker == JPEG_APP0 + 1 && marker->data_length > 6 && memcmp(marker->data, "Exif\0\0", 6) == 0) {
            exif = malloc(marker->data_length - 6);
            if (exif == NULL) longjmp(jerr.setjmp_buffer, 1);
            memcpy(exif, marker->data + 6, marker->data_length - 6);
            out->exif_len = marker->data_length - 6;
            break;
        }
    }
    if (cinfo.saw_JFIF_marker) {
        out->density_unit = cinfo.density_unit;
        out->x_density = cinfo.X_density;
    }
    out->width = (int)cinfo.image_width;
    out->height = (int)cinfo.image_height;

    if (!header_only) {
        cinfo.out_color_space = JCS_RGB;
        if (long_side > 0) {
            unsigned int full = cinfo.image_width > cinfo.image_height ? cinfo.image_width : cinfo.image_height;
            unsigned int denom = 8;
            while (denom > 1 && full / denom < (unsigned int)long_side) denom /= 2;
            cinfo.scale_num = 1;
            cinfo.scale_denom = denom;
        }
        jpeg_start_decompress(&cinfo);
        size_t row_len = (size_t)cinfo.output_width * 3u;
        rgb = malloc(row_len * cinfo.output_height);
        if (rgb == NULL) longjmp(jerr.setjmp_buffer, 1);
        while (cinfo.output_scanline < cinfo.output_height) {
            JSAMPROW row = rgb + (size_t)cinfo.output_scanline * row_len;
            jpeg_read_scanlines(&cinfo, &row, 1);
        }
        jpeg_finish_decompress(&cinfo);
        out->width = (int)cinfo.output_width;
        out->height = (int)cinfo.output_height;
    }

    jpeg_destroy_decompress(&cinfo);
    fclose(file);
    out->rgb = rgb;
    out->icc = icc;
    out->exif = exif;
    return 0;
}

/* Writes 8-bit RGB as a JPEG, with an ICC profile when given: for tests. */
int cerealgrain_codec_jpeg_write(const char* path, const unsigned char* rgb, int width, int height,
                                 const unsigned char* icc, unsigned int icc_len,
                                 const unsigned char* exif, unsigned int exif_len) {
    FILE* volatile file = fopen(path, "wb");
    if (file == NULL) return -1;
    struct jpeg_compress_struct cinfo;
    struct codec_jpeg_error jerr;
    cinfo.err = jpeg_std_error(&jerr.pub);
    jerr.pub.error_exit = codec_jpeg_error_exit;
    if (setjmp(jerr.setjmp_buffer)) {
        jpeg_destroy_compress(&cinfo);
        fclose(file);
        return -2;
    }
    jpeg_create_compress(&cinfo);
    jpeg_stdio_dest(&cinfo, file);
    cinfo.image_width = (JDIMENSION)width;
    cinfo.image_height = (JDIMENSION)height;
    cinfo.input_components = 3;
    cinfo.in_color_space = JCS_RGB;
    jpeg_set_defaults(&cinfo);
    jpeg_set_quality(&cinfo, 100, TRUE);
    jpeg_start_compress(&cinfo, TRUE);
    if (exif != NULL) {
        unsigned char* marker = malloc(exif_len + 6);
        if (marker == NULL) longjmp(jerr.setjmp_buffer, 1);
        memcpy(marker, "Exif\0\0", 6);
        memcpy(marker + 6, exif, exif_len);
        jpeg_write_marker(&cinfo, JPEG_APP0 + 1, marker, exif_len + 6);
        free(marker);
    }
    if (icc != NULL) jpeg_write_icc_profile(&cinfo, icc, icc_len);
    while (cinfo.next_scanline < cinfo.image_height) {
        JSAMPROW row = (JSAMPROW)(rgb + (size_t)cinfo.next_scanline * (size_t)width * 3u);
        jpeg_write_scanlines(&cinfo, &row, 1);
    }
    jpeg_finish_compress(&cinfo);
    jpeg_destroy_compress(&cinfo);
    fclose(file);
    return 0;
}
