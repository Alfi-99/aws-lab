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
"""Backend Flask untuk Praktikum AWS Multi-AZ (V4).

Endpoint:
  GET  /, /health   -> health check ALB (tidak bergantung pada RDS/EFS)
  GET  /info        -> Instance ID, AZ, status RDS & EFS
  GET/POST /notes   -> Buku Tamu (Amazon RDS MySQL)
  GET/POST /efs-log -> Log bersama lintas AZ (Amazon EFS)
"""
import os
import datetime
import urllib.request

import pymysql
from flask import Flask, request, jsonify

app = Flask(__name__)


@app.after_request
def add_headers(response):
    response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
    response.headers["Pragma"] = "no-cache"
    response.headers["Access-Control-Allow-Origin"] = "*"
    response.headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
    response.headers["Access-Control-Allow-Headers"] = "Content-Type"
    return response

# Konfigurasi dari environment variable (diisi lewat /etc/webapp.env oleh User Data)
DB_HOST = os.environ.get("DB_HOST", "localhost")
DB_USER = os.environ.get("DB_USER", "admin")
DB_PASS = os.environ.get("DB_PASS", "")  # sengaja tanpa default demi keamanan
DB_NAME = os.environ.get("DB_NAME", "labdb")
EFS_DIR = os.environ.get("EFS_DIR", "/mnt/efs")
EFS_LOG_FILE = os.path.join(EFS_DIR, "shared_log.txt")

_metadata_cache = None
_db_ready = False


def utc_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def get_ec2_metadata():
    """Ambil Instance ID dan AZ via IMDSv2 (di-cache karena nilainya tidak berubah)."""
    global _metadata_cache
    if _metadata_cache:
        return _metadata_cache
    try:
        token_req = urllib.request.Request(
            "http://169.254.169.254/latest/api/token",
            method="PUT",
            headers={"X-aws-ec2-metadata-token-ttl-seconds": "21600"},
        )
        with urllib.request.urlopen(token_req, timeout=2) as resp:
            token = resp.read().decode("utf-8")

        def fetch(path):
            req = urllib.request.Request(
                f"http://169.254.169.254/latest/meta-data/{path}",
                headers={"X-aws-ec2-metadata-token": token},
            )
            with urllib.request.urlopen(req, timeout=2) as resp:
                return resp.read().decode("utf-8")

        _metadata_cache = (fetch("instance-id"), fetch("placement/availability-zone"))
        return _metadata_cache
    except Exception:
        return "local-dev-instance", "local-az"


def efs_is_mounted():
    """True hanya jika EFS benar-benar ter-mount (bukan sekadar folder lokal)."""
    return os.path.ismount(EFS_DIR)


def get_db_connection():
    return pymysql.connect(
        host=DB_HOST,
        user=DB_USER,
        password=DB_PASS,
        database=DB_NAME,
        cursorclass=pymysql.cursors.DictCursor,
        connect_timeout=3,
    )


def init_db():
    """Buat tabel notes jika belum ada (berhenti mencoba setelah berhasil)."""
    global _db_ready
    if _db_ready:
        return
    try:
        conn = get_db_connection()
        with conn.cursor() as cursor:
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS notes (
                    id INT AUTO_INCREMENT PRIMARY KEY,
                    author VARCHAR(100) NOT NULL,
                    message TEXT NOT NULL,
                    handled_by_az VARCHAR(50),
                    created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
                )
                """
            )
        conn.commit()
        conn.close()
        _db_ready = True
    except Exception as e:
        print(f"Peringatan init_db: {e}")


# 1. Health check ALB: sengaja ringan agar instance tidak dianggap unhealthy
#    hanya karena RDS/EFS bermasalah sesaat.
@app.route("/", methods=["GET"])
@app.route("/health", methods=["GET"])
def health_check():
    return jsonify({"status": "healthy"}), 200


# 2. Info instance & status koneksi
@app.route("/info", methods=["GET"])
def server_info():
    instance_id, az = get_ec2_metadata()
    try:
        get_db_connection().close()
        rds_ok = True
    except Exception:
        rds_ok = False

    return jsonify(
        {
            "instance_id": instance_id,
            "availability_zone": az,
            "rds_connected": rds_ok,
            "efs_ready": efs_is_mounted(),
            "server_time_utc": utc_now(),
        }
    )


# 3. Demo Amazon RDS
@app.route("/notes", methods=["GET", "POST"])
def handle_notes():
    init_db()
    instance_id, az = get_ec2_metadata()

    if request.method == "POST":
        data = request.get_json(silent=True) or {}
        author = (data.get("author") or "").strip()
        message = (data.get("message") or "").strip()
        if not author or not message:
            return jsonify({"error": "Nama dan pesan wajib diisi."}), 400
        try:
            conn = get_db_connection()
            with conn.cursor() as cursor:
                cursor.execute(
                    "INSERT INTO notes (author, message, handled_by_az) VALUES (%s, %s, %s)",
                    (author[:100], message, f"{az} ({instance_id})"),
                )
            conn.commit()
            conn.close()
            return jsonify({"status": "saved", "handled_by_az": az}), 201
        except Exception as e:
            return jsonify({"error": f"Gagal menulis ke RDS: {e}"}), 500

    try:
        conn = get_db_connection()
        with conn.cursor() as cursor:
            cursor.execute(
                "SELECT id, author, message, handled_by_az, "
                "DATE_FORMAT(created_at, '%Y-%m-%d %H:%i:%s') AS created_at "
                "FROM notes ORDER BY id DESC LIMIT 20"
            )
            rows = cursor.fetchall()
        conn.close()
        return jsonify({"notes": rows, "served_by_az": az})
    except Exception as e:
        return jsonify({"error": f"Gagal membaca RDS: {e}", "notes": []}), 500


# 4. Demo Amazon EFS
@app.route("/efs-log", methods=["GET", "POST"])
def handle_efs_log():
    instance_id, az = get_ec2_metadata()

    if not efs_is_mounted():
        return jsonify({"error": "EFS belum ter-mount di instance ini.", "logs": []}), 503

    if request.method == "POST":
        data = request.get_json(silent=True) or {}
        text = (data.get("text") or "Ping dari peserta").strip()
        line = f"[{utc_now()}] [{az} | {instance_id}] {text}\n"
        try:
            with open(EFS_LOG_FILE, "a", encoding="utf-8") as f:
                f.write(line)
            return jsonify({"status": "logged", "entry": line.strip()}), 201
        except Exception as e:
            return jsonify({"error": f"Gagal menulis ke EFS: {e}"}), 500

    try:
        if not os.path.exists(EFS_LOG_FILE):
            return jsonify({"logs": [], "served_by_az": az})
        with open(EFS_LOG_FILE, "r", encoding="utf-8") as f:
            lines = [ln.strip() for ln in f.readlines()[-20:]]
        lines.reverse()
        return jsonify({"logs": lines, "served_by_az": az})
    except Exception as e:
        return jsonify({"error": f"Gagal membaca EFS: {e}", "logs": []}), 500


if __name__ == "__main__":
    init_db()
    app.run(host="0.0.0.0", port=80)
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
