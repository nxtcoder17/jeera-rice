#! /usr/bin/env bash

dir="$HOME/Pictures/screenshots"

while (($#)); do
  case "$1" in
  --region) REGION_ONLY=1 ;;
  --output)
    [[ -z "$2" ]] && {
      echo "${0##*/}: --output needs a path" >&2
      exit 1
    }
    out="$2"
    shift
    ;;
  *)
    echo "usage: ${0##*/} [--region] [--output PATH]" >&2
    exit 1
    ;;
  esac
  shift
done

picture_path="${out:-$dir/Screenshot-$(date +%F_%T).png}"
mkdir -p "$(dirname "$picture_path")"

if [[ "$XDG_BACKEND" = wayland ]]; then
  region=()
  [[ -n "$REGION_ONLY" ]] && {
    REGION=$(slurp) || exit
    region=(-g "$REGION")
  }

  grim "${region[@]}" - | wl-copy && wl-paste >"$picture_path" && notify-send -a "Screenshot" -i "$picture_path" "Screenshot Taken"
  echo -n "$picture_path" | wl-copy
  exit 0
fi

# for X11
[[ -n "$REGION_ONLY" ]] && scrot -s "$picture_path" || scrot "$picture_path"
dragon-drop -x "$picture_path" >/dev/null 2>&1
