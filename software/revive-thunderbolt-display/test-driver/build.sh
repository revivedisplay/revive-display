set -e
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/bp.list
apt-get update -qq; apt-get install -y -qq --no-install-recommends linux-headers-7.3.4+deb13-amd64 make gcc kmod python3-minimal >/dev/null
cp -r /w/src /tmp/b; python3 -I /w/patch.py /tmp/b; python3 -I /w/patch-answer.py /tmp/b; python3 -I /w/patch-flood.py /tmp/b; python3 -I /w/patch-fast.py /tmp/b; python3 -I /w/patch-screen.py /tmp/b
make -j6 -C /lib/modules/7.3.4+deb13-amd64/build M=/tmp/b CONFIG_USB4=m CONFIG_USB4_NET= modules 2>&1 | grep -vE "^  (CC|LD)" | tail -30
mkdir -p /w/out-screen; cp /tmp/b/thunderbolt.ko /w/out-screen/; modinfo /tmp/b/thunderbolt.ko | grep -E "vermagic|depends|revive"
