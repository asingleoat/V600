#!/bin/bash
# Install/uninstall the interpreter shim for USB traffic capture.
# Requires: sudo (writes to /Library)

BUNDLE="/Library/Image Capture/Support/EPSON/Epson Scan 2/Models/ES00A1/Interpreter A1.bundle/Contents/MacOS"
REAL="$BUNDLE/Interpreter A1"
BACKUP="$BUNDLE/Interpreter A1.real"
SHIM="$(dirname "$0")/interp_shim.bundle"

case "$1" in
    install)
        if [ -f "$BACKUP" ]; then
            echo "Shim already installed (backup exists)"
            exit 1
        fi
        echo "Installing shim..."
        sudo cp "$REAL" "$BACKUP"
        sudo cp "$SHIM" "$REAL"
        echo "Done. Run Epson Scan 2, then check /tmp/esci_trace.log"
        ;;
    uninstall)
        if [ ! -f "$BACKUP" ]; then
            echo "No backup found — shim not installed"
            exit 1
        fi
        echo "Uninstalling shim..."
        sudo mv "$BACKUP" "$REAL"
        echo "Done. Original interpreter restored."
        ;;
    *)
        echo "Usage: $0 {install|uninstall}"
        exit 1
        ;;
esac
