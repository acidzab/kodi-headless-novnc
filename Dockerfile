ARG BASE_IMAGE="ubuntu:26.04"
ARG EASY_NOVNC_IMAGE="fhriley/easy-novnc:1.6.0"

FROM $EASY_NOVNC_IMAGE AS easy-novnc

# ============================================================================
# The libraries Kodi links are built here by Kodi's own tools/depends, the way
# the Linux Jenkins job does it (configure-depends + make-depends); the
# internal ones (ENABLE_INTERNAL_*) are built by Kodi's cmake in the Kodi
# stage, as in Jenkins. Layers go from the least to the most often changed,
# so a patch only rebuilds what comes after it:
#   patches/depends/*.patch  version bumps of depends  -> everything
#   patches/*.patch          Kodi only                 -> Kodi + internal libs
# Layout: ${DEPENDS_PREFIX}/<triplet>-release (target libs, static) and
# ${DEPENDS_PREFIX}/<triplet>-native (build tools).
# ============================================================================
FROM $BASE_IMAGE AS depends

ARG DEBIAN_FRONTEND="noninteractive"
ARG KODI_BRANCH="master"
ARG DEPENDS_PREFIX="/opt/kodi-deps"
ARG CFLAGS=
ARG CXXFLAGS=

# Host packages, only what depends and Kodi's cmake need from the system
# (depends builds its own autotools, gettext, cmake, meson, ninja, nasm,
# pkgconf, bison, python3, swig, zlib, ...):
#   gcc g++ make patch perl            toolchain; OpenSSL/autotools; Makefile patches
#   git curl ca-certificates           clone + git apply; tarball downloads
#   tar gzip bzip2 xz-utils unzip      tarballs; unzip for Pillow's egg
#   gawk flex gperf                    as in docs/README.Android.md (heimdal,
#                                      fontconfig)
#   python3                            native heimdal's configure
#   libcurl4-openssl-dev               native cmake (bootstrapped --system-curl)
#   libx11-dev libxext-dev             FindX (x11, xext)
#   libxrandr-dev                      FindXRandR
#   libgl-dev libegl-dev               FindOpenGl, FindEGL, FindGLX (libgl-dev
#                                      pulls libglx-dev with glx.pc)
# depends does not build X11/GL: its linux-system-x11-libs and
# linux-system-gl-libs targets link the system .pc files into the prefix
# (links to .pc files of packages not installed here are left dangling and
# only matter for mesa/libva, which are not built).
RUN apt-get update -y \
  && apt-get install -y --no-install-recommends \
    bzip2 \
    ca-certificates \
    curl \
    flex \
    g++ \
    gawk \
    gcc \
    git \
    gperf \
    gzip \
    libcurl4-openssl-dev \
    libegl-dev \
    libgl-dev \
    libx11-dev \
    libxext-dev \
    libxrandr-dev \
    make \
    patch \
    perl \
    python3 \
    tar \
    unzip \
    xz-utils \
  && rm -rf /var/lib/apt/lists/*

RUN git clone --depth=1 --branch ${KODI_BRANCH} https://github.com/xbmc/xbmc.git /tmp/xbmc

# They touch the same files, so they are applied one at a time, in name order.
COPY patches/depends/ /patches/depends/
RUN cd /tmp/xbmc \
 && for p in /patches/depends/*.patch; do \
      git apply --ignore-whitespace "$p" || exit 1; \
    done

# Same as tools/buildsteps/linux/configure-depends. There is no x11-only
# platform (x86 gets "x11 wayland gbm", ARM "wayland gbm"): the target list
# below is explicit, so nothing wayland/gbm is built, and the Kodi stage sets
# CORE_PLATFORM_NAME=x11. VAAPI/VDPAU are off in Kodi, so ffmpeg does not need
# them either (on x86 they are depends' ffmpeg default).
RUN cd /tmp/xbmc/tools/depends \
 && ./bootstrap \
 && ./configure \
      --prefix=${DEPENDS_PREFIX} \
      --host=$(gcc -dumpmachine) \
      --with-toolchain=/usr \
      --with-rendersystem=gl \
      --with-tarballs=/tmp/tarballs \
      --with-target-cflags="${CFLAGS}" \
      --with-target-cxxflags="${CXXFLAGS}" \
      --with-ffmpeg-options="--disable-vaapi --disable-vdpau" \
      --disable-debug

# Native tools, all of them as in tools/buildsteps/linux/make-native-depends.
# The serial retry is the one make-depends and make-xbmc do (make-native-depends
# has none): it gets past the rare parallel race, here, for the target libraries and for Kodi.
RUN cd /tmp/xbmc/tools/depends \
 && (make -j $(nproc) -C native || make -C native)

# Target libraries of depends' own linux list (tools/depends/target/Makefile)
# that this build uses; their order comes from the Makefile's dependency rules.
# Left out: dbus, libinput/libevdev/mtdev/libudev, libusb, libshairplay,
# pipewire, libcdio, libva (features disabled in Kodi), wayland/gbm; ffmpeg
# is built in the next step.
RUN cd /tmp/xbmc/tools/depends \
 && T="linux-system-x11-libs linux-system-gl-libs \
       alsa-lib bzip2 dav1d expat fontconfig freetype2 freetype2-noharfbuzz \
       fribidi fstrcmp gettext gmp gnutls harfbuzz libdrm libffi libgcrypt \
       libgpg-error libjpeg-turbo libplist libpng libuuid libxml2 nettle \
       openssl python3 pythonmodule-pil pythonmodule-pycryptodome samba-gplv3 \
       sqlite3 tinyxml xz" \
 && (make -j $(nproc) -C target ${T} || make -C target ${T})

# ffmpeg in depends like Jenkins (ENABLE_INTERNAL_FFMPEG is OFF by default),
# from its own directory: target/Makefile would pull libva in on x86.
RUN make -j $(nproc) -C /tmp/xbmc/tools/depends/target/ffmpeg

# Collect what the runtime image needs from Python:
#   /out/python-version "X.Y" read from Kodi's own PYTHON3-VERSION, so a Python
#                       minor bump in Kodi needs no change here
#   /out/kodi-python    stdlib + Pillow/PyCryptodome (opt-1 .pyc, Kodi runs
#                       with PYTHONOPTIMIZE) laid out as lib/pythonX.Y
RUN PYTHON_VERSION=$(sed -n 's/^VERSION=\([0-9]*\.[0-9]*\)\..*/\1/p' /tmp/xbmc/tools/depends/target/python3/PYTHON3-VERSION) \
 && test -n "${PYTHON_VERSION}" \
 && P=$(ls -d ${DEPENDS_PREFIX}/*-release) \
 && N=$(ls -d ${DEPENDS_PREFIX}/*-native) \
 && mkdir -p /out/kodi-python/lib \
 && echo "${PYTHON_VERSION}" > /out/python-version \
 && L=${P}/lib/python${PYTHON_VERSION} \
 && rm -rf ${L}/test ${L}/idlelib ${L}/turtledemo ${L}/tkinter ${L}/ensurepip \
 && (${N}/bin/python3 -O -m compileall -q ${L} || true) \
 && cp -a ${L} /out/kodi-python/lib/python${PYTHON_VERSION}

# ============================================================================
# Kodi itself, against the depends prefix (tools/buildsteps/linux/
# configure-xbmc + make-xbmc). Same source tree as the depends stage.
# ============================================================================
FROM depends AS build

ARG CFLAGS=
ARG CXXFLAGS=
ARG WITH_CPU=

# Mesa's EGL headers for Kodi itself (not needed by depends, so kept out of
# the depends stage and its cache): libegl-dev is only glvnd's egl.h/eglext.h,
# and without Mesa's EGL/eglext_angle.h the configure leaves HAVE_EGLEXTANGLE
# off and windowing/X11/GLContextEGL.h falls back to EGL/eglextchromium.h,
# which Mesa no longer ships.
ARG DEBIAN_FRONTEND="noninteractive"
RUN apt-get update -y \
  && apt-get install -y --no-install-recommends \
    libegl1-mesa-dev \
  && rm -rf /var/lib/apt/lists/*

# Kodi-only patches (not the ones in depends/), one at a time, in name order.
COPY patches/ /patches/
RUN cd /tmp/xbmc \
 && for p in /patches/*.patch; do \
      [ -e "$p" ] || continue; \
      git apply --ignore-whitespace "$p" || exit 1; \
    done

# depends' linux-system-gl-libs links egl/gl/glu/gbm.pc into the prefix but
# not glx.pc (libglx-dev, pulled in by libgl-dev), and Kodi's FindGLX only
# looks for it with pkg-config.
RUN P=$(ls -d /opt/kodi-deps/*-release) \
 && ln -sf /usr/lib/$(gcc -dumpmachine)/pkgconfig/glx.pc ${P}/lib/pkgconfig/glx.pc

# cmakebuildsys runs the native cmake with depends' Toolchain.cmake
# (KODI_DEPENDSBUILD): libraries, pkg-config and the static Python and its
# dependencies all come from the prefix. ENABLE_INTERNAL_* are left at their
# defaults, as in Jenkins: linux/ArchSetup.cmake sets USE_INTERNAL_LIBS=ON in
# a depends build, so Kodi builds crossguid, fmt, spdlog, curl, libass, ... with
# ExternalProject; dav1d/ffmpeg/fstrcmp are taken from the prefix.
RUN make -C /tmp/xbmc/tools/depends/target/cmakebuildsys \
      BUILD_DIR=/tmp/xbmc/build \
      CMAKE_EXTRA_ARGUMENTS="${WITH_CPU} \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DCMAKE_INSTALL_LIBDIR=/usr/lib \
        -DCORE_PLATFORM_NAME=x11 \
        -DAPP_RENDER_SYSTEM=gl \
        -DENABLE_AIRTUNES=OFF \
        -DENABLE_ALSA=ON \
        -DENABLE_AVAHI=OFF \
        -DENABLE_BLUETOOTH=OFF \
        -DENABLE_BLURAY=OFF \
        -DENABLE_CAP=OFF \
        -DENABLE_CEC=OFF \
        -DENABLE_DBUS=OFF \
        -DENABLE_DVDCSS=OFF \
        -DENABLE_MARIADBCLIENT=ON \
        -DENABLE_MYSQLCLIENT=OFF \
        -DENABLE_EVENTCLIENTS=OFF \
        -DENABLE_GLX=ON \
        -DENABLE_LCMS2=OFF \
        -DENABLE_LIBUSB=OFF \
        -DENABLE_LIRCCLIENT=OFF \
        -DENABLE_NFS=ON \
        -DENABLE_OPTICAL=OFF \
        -DENABLE_PIPEWIRE=OFF \
        -DENABLE_PULSEAUDIO=OFF \
        -DENABLE_SNDIO=OFF \
        -DENABLE_TESTING=OFF \
        -DENABLE_UDEV=OFF \
        -DENABLE_UPNP=OFF \
        -DENABLE_VAAPI=OFF \
        -DENABLE_VDPAU=OFF"

RUN (make -j $(nproc) -C /tmp/xbmc/build || make -C /tmp/xbmc/build) \
 && make -C /tmp/xbmc/build DESTDIR=/tmp/kodi-build install

# Slim down what the runtime image copies (own layer, so it never re-runs the
# Kodi build above):
# - strip every ELF file: kodi-x11 statically links all of depends' libraries
#   together with their symbol tables, unlike the stripped .so of a distro;
#   same for Pillow's/PyCryptodome's extension modules
# - drop what is only for building binary addons against this Kodi (headers,
#   cmake helpers, python stubs)
RUN rm -rf /tmp/kodi-build/usr/include \
           /tmp/kodi-build/usr/lib/kodi/cmake \
           /tmp/kodi-build/usr/share/kodi/cmake \
           /tmp/kodi-build/usr/share/kodi/python-stubs \
 && find /tmp/kodi-build/usr/lib /out/kodi-python -type f | while read -r f; do \
      if [ "$(head -c 4 "$f" | tail -c 3)" = "ELF" ]; then \
        strip --strip-unneeded "$f" || exit 1; \
      fi; \
    done

# Install kodi-send and xbmcclient
RUN install -Dm755 \
	/tmp/xbmc/tools/EventClients/Clients/KodiSend/kodi-send.py \
	/tmp/kodi-build/usr/bin/kodi-send \
 && install -Dm644 \
	/tmp/xbmc/tools/EventClients/lib/python/xbmcclient.py \
	/tmp/kodi-build/usr/lib/python$(cat /out/python-version)/xbmcclient.py

# ============================================================================
# Final runtime image
# ============================================================================
FROM $BASE_IMAGE

ARG DEBIAN_FRONTEND="noninteractive"

# Install runtime dependencies. The depends libraries are static inside
# kodi.bin except alsa-lib and libdrm (shared in depends too, their sonames
# resolve to the packages below); X11/GL always come from the system.
# fontconfig-config: depends' fontconfig looks for its config under the depends
# prefix, so supervisord.conf points FONTCONFIG_FILE at /etc/fonts.
# No samba-common-bin: it was there for the distro's libsmbclient, the static
# one from depends never reads /etc/samba (Kodi writes its own smb.conf under
# ~/.kodi/.smb).
RUN apt-get update -y \
  && apt-get install -y --no-install-recommends \
    alsa-base \
    ca-certificates \
    curl \
    fontconfig-config \
    gosu \
    libasound2t64 \
    libdrm2 \
    libegl1 \
    libgl1 \
    libxrandr2 \
    supervisor \
    tigervnc-standalone-server \
    tigervnc-tools \
    tzdata \
  && rm -rf /tmp/* /var/lib/apt/lists/* /var/tmp/* \
  && echo 'pcm.!default = null;' > /etc/asound.conf

# Python stdlib for Kodi's embedded (static) interpreter. It lives outside
# /usr/lib so it never mixes with the system Python used by supervisor;
# supervisord.conf points PYTHONHOME of the kodi process here. Taken from the
# build stage, where its extension modules got stripped.
COPY --from=build /out/kodi-python /opt/kodi-python

# Copy Kodi from build stage
COPY --from=build /tmp/kodi-build/usr/ /usr/

# Fail the build if Kodi's binaries need a shared lib that is not in this image
# (depends libs are static; whatever is left comes from the apt list above).
RUN for b in /usr/lib/kodi/kodi-*; do \
      if ldd "$b" 2>/dev/null | grep -q "not found"; then \
        ldd "$b" | grep "not found"; exit 1; \
      fi; \
    done

# Copy easy-novnc
COPY --from=easy-novnc /usr/local/bin/easy-novnc /usr/local/bin/easy-novnc

# Copy configuration files
COPY supervisord.conf /etc/
COPY advancedsettings.xml /usr/share/kodi/
COPY docker-entrypoint.sh /

# Create app user and group
RUN groupadd --gid 2000 app \
  && useradd --home-dir /data --shell /bin/bash --uid 2000 --gid 2000 app

# Environment variables
ENV KODI_UID=2000 \
    KODI_GID=2000 \
    KODI_DB_HOST=mysql \
    KODI_DB_PORT=3306 \
    KODI_DB_USER=kodi \
    KODI_DB_PASS=kodi \
    KODI_UMASK=002 \
    KODI_NOVNC_PORT=8001

VOLUME /data

# Expose ports
EXPOSE 5900/tcp 8001/tcp 8080/tcp 9090/tcp 9777/udp

# Health check
HEALTHCHECK --start-period=5s --interval=30s --retries=1 --timeout=5s \
  CMD /usr/bin/supervisorctl status all >/dev/null || exit 1

CMD ["/docker-entrypoint.sh"]
