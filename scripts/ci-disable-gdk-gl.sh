# Sourced by CI test steps that run GTK under Xvfb: keeps GDK from
# initialising GL, which on a GPU-less X server only produces Mesa DRI3
# warnings. GTK 4.16 moved the switch from GDK_DEBUG=gl-disable to
# GDK_DISABLE=gl and warns about the old spelling, so pick by version.
if pkg-config --atleast-version=4.16 gtk4; then
    export GDK_DISABLE=gl
else
    export GDK_DEBUG=gl-disable
fi
