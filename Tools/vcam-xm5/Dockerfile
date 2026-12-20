# Derived from the local vcam-fuji image (left untouched) for the trailer rig:
#  - the fuji_x_t5 profile reports itself as an X-M5 (model string and Wi-Fi name);
#  - PTP CreationDate comes from the file's mtime (the capture time on our card) instead of
#    its ctime, which on a copied card is the copy time and put every photo under "Today";
#  - iproute2 for tc, so film.sh can hold the link to camera Wi-Fi speed.
FROM vcam-fuji
WORKDIR /vcam
RUN (command -v tc || (apt-get update && apt-get install -y --no-install-recommends iproute2)) >/dev/null \
 && command -v tc
RUN sed -i 's/strcpy(cam->model, "X-T5");/strcpy(cam->model, "X-M5");/; s/"FUJIFILM-XT5-" FUJI_SSID_ID/"FUJIFILM-XM5-" FUJI_SSID_ID/' src/fuji/fuji.c \
 && sed -i 's/xtime = cur->stbuf.st_ctime;/xtime = cur->stbuf.st_mtime;/' src/ops.c \
 && grep -n '"X-M5"' src/fuji/fuji.c && ! grep -n 'st_ctime;' src/ops.c \
 && cmake --build build
