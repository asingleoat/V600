/*
 * Interpreter A1 shim — logs all ESC/I commands between Epson Scan 2
 * and the real interpreter bundle.
 *
 * Install:
 *   1. mv "Interpreter A1" "Interpreter A1.real"
 *   2. cp interp_shim.dylib "Interpreter A1"
 *
 * Restore:
 *   1. mv "Interpreter A1.real" "Interpreter A1"
 *
 * Log goes to /tmp/esci_trace.bin (binary) and /tmp/esci_trace.log (text).
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <dlfcn.h>
#include <time.h>

/* Real interpreter function pointers */
static int8_t (*real_INTInit)(void* read_cb, void* write_cb, void* handle);
static int8_t (*real_INTWrite)(uint8_t* buf, uint32_t len);
static int8_t (*real_INTRead)(uint8_t* buf, uint32_t len);
static void   (*real_INTClose)(void);

static FILE* logf = NULL;
static FILE* binf = NULL;
static void* real_bundle = NULL;

static void ensure_log(void) {
    if (!logf) {
        logf = fopen("/tmp/esci_trace.log", "w");
        if (logf) setbuf(logf, NULL); /* unbuffered */
    }
    if (!binf) {
        binf = fopen("/tmp/esci_trace.bin", "wb");
        if (binf) setbuf(binf, NULL);
    }
}

static void log_hex(const char* prefix, const uint8_t* buf, uint32_t len) {
    ensure_log();
    if (!logf) return;

    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    fprintf(logf, "[%ld.%03ld] %s (%u bytes):", ts.tv_sec, ts.tv_nsec / 1000000, prefix, len);

    uint32_t dump = len < 128 ? len : 128;
    for (uint32_t i = 0; i < dump; i++)
        fprintf(logf, " %02x", buf[i]);
    if (len > dump)
        fprintf(logf, " ... (%u more)", len - dump);
    fprintf(logf, "\n");

    /* Binary log: tag(1) + len(4) + data */
    if (binf) {
        uint8_t tag = (prefix[0] == 'W') ? 0x01 : 0x02; /* Write=1, Read=2 */
        fwrite(&tag, 1, 1, binf);
        fwrite(&len, 4, 1, binf);
        fwrite(buf, 1, len, binf);
    }
}

static void load_real(void) {
    if (real_bundle) return;

    /* Load the real interpreter from the renamed file */
    const char* real_path =
        "/Library/Image Capture/Support/EPSON/Epson Scan 2/Models/ES00A1/"
        "Interpreter A1.bundle/Contents/MacOS/Interpreter A1.real";

    ensure_log();
    if (logf) fprintf(logf, "SHIM: Loading real interpreter from: %s\n", real_path);

    real_bundle = dlopen(real_path, RTLD_NOW);
    if (!real_bundle) {
        const char* err = dlerror();
        if (logf) fprintf(logf, "SHIM: dlopen FAILED: %s\n", err);
        fprintf(stderr, "SHIM: Failed to load real interpreter: %s\n", err);
        return;
    }

    real_INTInit  = dlsym(real_bundle, "INTInit");
    real_INTWrite = dlsym(real_bundle, "INTWrite");
    real_INTRead  = dlsym(real_bundle, "INTRead");
    real_INTClose = dlsym(real_bundle, "INTClose");

    ensure_log();
    if (logf) fprintf(logf, "=== SHIM: Real interpreter loaded ===\n");
}

/* Exported wrapper functions */

int8_t INTInit(void* read_cb, void* write_cb, void* handle) {
    load_real();
    ensure_log();
    if (logf) fprintf(logf, "=== INTInit called ===\n");

    if (!real_INTInit) return 0;
    int8_t ret = real_INTInit(read_cb, write_cb, handle);
    if (logf) fprintf(logf, "=== INTInit returned %d ===\n", ret);
    return ret;
}

int8_t INTWrite(uint8_t* buf, uint32_t len) {
    load_real();
    log_hex("WRITE", buf, len);

    if (!real_INTWrite) return 0;
    int8_t ret = real_INTWrite(buf, len);

    ensure_log();
    if (logf) fprintf(logf, "  -> INTWrite returned %d\n", ret);
    return ret;
}

int8_t INTRead(uint8_t* buf, uint32_t len) {
    load_real();

    if (!real_INTRead) return 0;
    int8_t ret = real_INTRead(buf, len);

    log_hex("READ", buf, len);
    if (logf) fprintf(logf, "  -> INTRead returned %d\n", ret);
    return ret;
}

void INTClose(void) {
    ensure_log();
    if (logf) fprintf(logf, "=== INTClose called ===\n");

    if (real_INTClose) real_INTClose();

    if (logf) { fclose(logf); logf = NULL; }
    if (binf) { fclose(binf); binf = NULL; }
}
