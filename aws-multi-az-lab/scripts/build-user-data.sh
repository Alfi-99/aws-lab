#!/bin/bash
# Membuat scripts/app-user-data.sh dari backend/app.py.
# Jalankan setiap kali app.py diubah:  bash scripts/build-user-data.sh
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=scripts/app-user-data.sh
cat > "$OUT" <<'HEAD'
#!/bin/bash
# === GANTI 3 NILAI DI BAWAH INI SESUAI LAB ANDA ===
EFS_ID="fs-XXXXXXXXXXXXXXXXX"
DB_HOST="lab-rds-mysql.xxxxxxxx.us-west-2.rds.amazonaws.com"
DB_PASS="GantiPasswordIni123"   # gunakan HURUF & ANGKA saja
DB_USER="admin"
DB_NAME="labdb"
# ===================================================

exec > >(tee /var/log/user-data.log) 2>&1
set -x

# 1. Instal paket (lewat NAT Instance). Tidak memakai "dnf update" agar boot cepat.
dnf install -y python3 python3-pip amazon-efs-utils
pip3 install flask pymysql gunicorn cryptography

# 2. Mount Amazon EFS (retry: mount target kadang belum siap)
mkdir -p /mnt/efs
for i in $(seq 1 10); do
  mount -t efs -o tls "${EFS_ID}:/" /mnt/efs && break
  echo "Mount EFS gagal (percobaan $i), ulangi 15 detik lagi..."
  sleep 15
done
grep -q "${EFS_ID}" /etc/fstab || echo "${EFS_ID}:/ /mnt/efs efs _netdev,tls 0 0" >> /etc/fstab

# 3. Tulis aplikasi
mkdir -p /opt/webapp
cat <<'EOF_APP' > /opt/webapp/app.py
HEAD
cat backend/app.py >> "$OUT"
cat >> "$OUT" <<'TAIL'
EOF_APP

# 4. Simpan kredensial di file terproteksi (bukan di unit file)
cat > /etc/webapp.env <<EOF_ENV
DB_HOST=${DB_HOST}
DB_USER=${DB_USER}
DB_PASS=${DB_PASS}
DB_NAME=${DB_NAME}
EFS_DIR=/mnt/efs
EOF_ENV
chmod 600 /etc/webapp.env

# 5. Systemd service: Gunicorn di port 80
cat > /etc/systemd/system/webapp.service <<'EOF_SVC'
[Unit]
Description=Flask AWS Multi-AZ Lab App
After=network-online.target remote-fs.target
Wants=network-online.target

[Service]
WorkingDirectory=/opt/webapp
EnvironmentFile=/etc/webapp.env
ExecStart=/usr/bin/python3 -m gunicorn --workers 2 --bind 0.0.0.0:80 app:app
Restart=always

[Install]
WantedBy=multi-user.target
EOF_SVC

systemctl daemon-reload
systemctl enable webapp
systemctl start webapp
TAIL
echo "OK -> $OUT"
