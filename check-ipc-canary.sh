#!/usr/bin/env bash
# analyze_libs.sh
# Recursively search for "lib" directories and scan all .so files inside them
# to check for stack canaries and PIC support using rabin2.

# ANSI color codes
GREEN="\033[1;32m"
RED="\033[1;31m"
YELLOW="\033[1;33m"
RESET="\033[0m"

# ---- Determine base search directory ----
if [[ $# -gt 1 ]]; then
    echo -e "${RED}Usage:${RESET} $0 [optional_path]"
    exit 1
fi

BASE_DIR="${1:-.}"   # Default to current directory if not provided

# Check if rabin2 is installed
if ! command -v rabin2 &>/dev/null; then
    echo -e "${RED}Error:${RESET} rabin2 not found. Please install radare2."
    exit 1
fi

# Check if directory exists
if [[ ! -d "$BASE_DIR" ]]; then
    echo -e "${RED}Error:${RESET} '$BASE_DIR' is not a valid directory."
    exit 1
fi

echo -e "${YELLOW}Searching for 'lib' directories under '$BASE_DIR'...${RESET}"
echo

# Find all lib directories
lib_dirs=$(find "$BASE_DIR" -type d -name "lib")

if [[ -z "$lib_dirs" ]]; then
    echo -e "${RED}No 'lib' directories found.${RESET}"
    exit 0
fi

# Process each lib directory
echo "$lib_dirs" | while read -r lib_dir; do

    echo -e "${YELLOW}Scanning: $lib_dir${RESET}"
    echo

    find "$lib_dir" -type f -name "*.so" -print0 | while IFS= read -r -d '' so_file; do

        info=$(rabin2 -I "$so_file" 2>/dev/null)

        if [[ -z "$info" ]]; then
            echo -e "${YELLOW}[SKIP]${RESET} $so_file (empty or unreadable)"
            continue
        fi

        has_canary=$(echo "$info" | grep -i "canary")
        has_pic=$(echo "$info" | grep -i "pic")

        if [[ -n "$has_canary" ]]; then
            canary_status="${GREEN}CANARY✓${RESET}"
        else
            canary_status="${RED}NO_CANARY✗${RESET}"
        fi

        if [[ -n "$has_pic" ]]; then
            pic_status="${GREEN}PIC✓${RESET}"
        else
            pic_status="${RED}NO_PIC✗${RESET}"
        fi

        arch=$(basename "$(dirname "$so_file")")
        libname=$(basename "$so_file")

        echo -e "[${YELLOW}$arch${RESET}] $libname: $canary_status, $pic_status"

        # Framework exception note
        if [[ "$libname" =~ (libreact_|libflutter|libruntimeexecutor) ]]; then
            echo -e "  ${YELLOW}⚠ Note:${RESET} Framework library – canary detection may be unreliable."
        fi

    done

    echo
done

echo -e "${YELLOW}Scan complete.${RESET}"
