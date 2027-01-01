set -e
echo "deb http://deb.debian.org/debian trixie-backports main" > /etc/apt/sources.list.d/bp.list
apt-get update -qq
apt-cache policy linux-headers-7.3.4+deb13-amd64 linux-source-7.3 | head -12
apt-get install -y -qq --no-install-recommends linux-headers-7.3.4+deb13-amd64 make gcc xz-utils >/dev/null
cd /tmp; apt-get download -qq linux-source-7.3; dpkg-deb -x linux-source-7.3*.deb s
mkdir -p /w/src; tar -xf s/usr/src/linux-source-7.3.tar.xz -C /w/src --strip-components=3 --wildcards '*/drivers/thunderbolt/*'
ls /w/src | head -50
cp -r /w/src /tmp/b; make -j4 -C /lib/modules/7.3.4+deb13-amd64/build M=/tmp/b CONFIG_USB4=m CONFIG_USB4_NET= modules 2>&1 | tail -25
mkdir -p /w/out; cp /tmp/b/*.ko /w/out/; modinfo /w/out/thunderbolt.ko | grep -E "vermagic|depends" || true
dpkg -s linux-headers-7.3.4+deb13-amd64 | grep Version
