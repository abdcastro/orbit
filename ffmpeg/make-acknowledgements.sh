#!/bin/zsh
# Writes Acknowledgements.txt from the license files inside the archives.   ./make-acknowledgements.sh <archives folder>
set -euo pipefail
HERE=${0:A:h}; DL=${1:A}; O="$HERE/Acknowledgements.txt"
f() { tar -xOf "$DL/$1" "$2" | tr -d '\r\f'; }
part() { print -r -- ""; print -r -- "================================================================================"; print -r -- "$1"; print -r -- "================================================================================"; print -r -- ""; }
{
cat <<'T'
ACKNOWLEDGEMENTS

Astraea Orbit includes FFmpeg 9.1 to work with audio and video. FFmpeg is a separate program inside
the app (Orbit.app/Contents/Helpers/ffmpeg) and is licensed under the GNU Lesser General Public
License, version 2.1 or later. It was built without its GPL and nonfree parts. FFmpeg is made by
the FFmpeg developers (https://ffmpeg.org); Astraea is not affiliated with them.

This FFmpeg also contains:

  LAME 4.0         MP3 encoding      GNU Library General Public License 2 or later   https://lame.sourceforge.io
  Opus 1.6.1       Opus encoding     BSD                                             https://opus-codec.org
  libvorbis 1.3.7  Ogg Vorbis        BSD                                             https://xiph.org/vorbis
  libogg 1.3.6     Ogg container     BSD                                             https://xiph.org/ogg
  libvpx 1.17.0    VP8 and VP9       BSD                                             https://www.webmproject.org
  dav1d 1.5.5      AV1 decoding      BSD                                             https://code.videolan.org/videolan/dav1d

SOURCE CODE. The complete source code of FFmpeg and every library above, unmodified, with the script
that builds them, is in Orbit-ffmpeg-source.zip, offered next to the download of Astraea Orbit. You
may replace Contents/Helpers/ffmpeg with your own build, and you may reverse engineer Orbit as far as
is needed to debug such a change. After replacing it, sign the app again for your own Mac:

  codesign --force --sign - /Applications/Orbit.app/Contents/Helpers/ffmpeg
  codesign --force --sign - /Applications/Orbit.app

There is no warranty for this software, to the extent permitted by law. The full licenses follow.
T
part "FFmpeg 9.1: GNU Lesser General Public License 2.1"; f ffmpeg-9.1.tar.xz ffmpeg-9.1/COPYING.LGPLv2.1
part "LAME 4.0"; f lame-4.0.tar.gz lame-4.0/LICENSE; print; f lame-4.0.tar.gz lame-4.0/COPYING
part "Opus 1.6.1"; f opus-1.6.1.tar.gz opus-1.6.1/COPYING
part "libvorbis 1.3.7"; f libvorbis-1.3.7.tar.xz libvorbis-1.3.7/COPYING
part "libogg 1.3.6"; f libogg-1.3.6.tar.gz libogg-1.3.6/COPYING
part "libvpx 1.17.0"; f libvpx-1.17.0.tar.gz libvpx-1.17.0/LICENSE; print; f libvpx-1.17.0.tar.gz libvpx-1.17.0/PATENTS
part "dav1d 1.5.5"; f dav1d-1.5.5.tar.bz2 dav1d-1.5.5/COPYING
} > "$O"
wc -l "$O"
