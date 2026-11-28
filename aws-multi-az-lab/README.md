# Praktikum AWS: Arsitektur Web High-Availability (Multi-AZ)

Membangun aplikasi web berbasis Python Flask + HTML/JavaScript yang tersebar di dua Availability Zone.

| Informasi | Detail |
| Region | US West (Oregon) `us-west-2` (AZ `us-west-2a` & `us-west-2b`) |

## Daftar Isi

1. [Ringkasan arsitektur](#1-ringkasan-arsitektur-dan-alur-trafik)
2. [Layanan yang Digunakan](#2-layanan-yang-digunakan)
3. [Prasyarat](#3-prasyarat)
4. [Langkah implementasi (Tahap 1–9)](#4-langkah-implementasi)
5. [Skenario pengujian](#5-skenario-pengujian)
6. [Troubleshooting](#6-troubleshooting)
7. [Clean-up resource](#7-clean-up-resource-wajib)

---

## 1. Ringkasan Arsitektur dan Alur Trafik

![Arsitektur Diagram](images/aws-multi-az-lab.jpeg)

1. **Ingress** — Pengguna membuka frontend di AWS Amplify. Permintaan `/api/...` diteruskan (rewrite) ke ALB di Public Subnet.
2. **Distribusi beban** — ALB membagi trafik ke instance EC2 (Flask + Gunicorn) yang dikelola Auto Scaling Group di Private Subnet A dan B.
3. **Egress** — EC2 di Private Subnet tidak punya IP publik. Trafik keluar (unduh paket OS/Python) lewat NAT Instance 1 (AZ a) dan NAT Instance 2 (AZ b), lalu IGW.
4. **Penyimpanan** — EC2 menulis log bersama ke Amazon EFS (mount target di kedua Private Subnet) dan menyimpan Buku Tamu ke Amazon RDS MySQL (Single-AZ, Private Subnet B).
5. **Event-driven** — Peluncuran/terminasi instance ASG ditangkap EventBridge lalu dikirim ke SNS sebagai email.

```mermaid
flowchart LR
    U[Pengguna] --> AMP[AWS Amplify<br/>Frontend HTML/JS]
    AMP -- "/api/* (rewrite)" --> ALB
    subgraph VPC["VPC 10.0.0.0/16"]
        subgraph PUB["Public Subnet A & B"]
            ALB[Application Load Balancer]
            NAT1[NAT Instance 1]
            NAT2[NAT Instance 2]
        end
        subgraph PRIV["Private Subnet A & B"]
            EC2A[EC2 Flask - AZ a]
            EC2B[EC2 Flask - AZ b]
            EFS[(Amazon EFS)]
        end
        RDS[(Amazon RDS MySQL<br/>Single-AZ, Private B)]
    end
    ALB --> EC2A & EC2B
    EC2A & EC2B --> RDS
    EC2A & EC2B --> EFS
    EC2A -. egress .-> NAT1
    EC2B -. egress .-> NAT2
    NAT1 & NAT2 --> IGW[Internet Gateway]
    ASG[Auto Scaling Group] -. event .-> EB[EventBridge] --> SNS[SNS Email]
```

---

## 2. Layanan yang Digunakan
Komponen yang dipakai dan catatannya:

| Layanan | Catatan untuk trainer |
| --- | --- |
| VPC, Subnet, IGW, Route Table | Gratis. **Jangan** buat NAT Gateway / Elastic IP menganggur. |
| NAT Instance ×2 (`t3.micro`) | Pengganti NAT Gateway agar biaya minimal. Wajib matikan Source/Dest Check. |
| EC2 Backend + ASG (`t3.micro`) | ASG sendiri gratis; yang dihitung instance-nya. Total 4 EC2 × ±4 jam. |
| Application Load Balancer | Cukup 1 ALB. Tetap dihitung per jam, **hapus setelah lab**. |
| Amazon RDS MySQL Single-AZ | `db.t3.micro` / `db.t4g.micro`, 20 GB gp2/gp3. **Jangan** aktifkan Multi-AZ. |
| Amazon EFS | Storage Standard; data lab hanya beberapa KB. |
| AWS Amplify | Hosting statis (deploy manual `.zip`). |
| EventBridge & SNS | Biaya sangat kecil / Always Free untuk volume lab. Pakai protokol **Email**. |

Sumber resmi (selalu cek versi terbaru): <https://aws.amazon.com/free/> · <https://aws.amazon.com/free/faqs/> · <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-free-tier-usage.html>

> 💡 Untuk akun **Free plan**, periksa di halaman Free Tier bahwa semua layanan di atas berstatus *eligible*. Jika ada yang tidak, upgrade ke *Paid plan* (kredit yang tersisa tetap terpakai) atau gunakan akun trainer.

**Catatan produksi untuk peserta:** NAT Instance dipakai hanya untuk menekan biaya lab. Di produksi, AWS merekomendasikan **NAT Gateway** (fully managed, bandwidth lebih tinggi, tanpa maintenance OS).

---

## 3. Prasyarat

- Akun AWS aktif (cek tipe akun, lihat Bagian 2).
- Region di console: **US West (Oregon) `us-west-2`**.
- Clone repo ini dan buat `frontend.zip`:
  ```bash
  git clone https://github.com/novazi/aws-multi-az-lab.git
  cd aws-multi-az-lab
  bash scripts/package-frontend.sh      # menghasilkan frontend.zip
  ```
  (Tanpa terminal: kompres file `frontend/index.html` menjadi `frontend.zip`, dengan `index.html` di **root** zip.)

---

## 4. Langkah Implementasi

### Tahap 1 — VPC Multi-AZ (tanpa NAT Gateway)

| Subnet | AZ | CIDR | Rute `0.0.0.0/0` |
| --- | --- | --- | --- |
| Public-Subnet-A | us-west-2a | 10.0.1.0/24 | Internet Gateway |
| Public-Subnet-B | us-west-2b | 10.0.2.0/24 | Internet Gateway |
| Private-Subnet-A | us-west-2a | 10.0.11.0/24 | NAT-Instance-1 |
| Private-Subnet-B | us-west-2b | 10.0.12.0/24 | NAT-Instance-2 |

1. **VPC → Create VPC → VPC and more**.
2. Name tag `lab`, IPv4 CIDR `10.0.0.0/16`, **2 AZ** (`us-west-2a`, `us-west-2b`), **2 public** + **2 private** subnet, **NAT gateways: None**, **VPC endpoints: None**, centang **Enable DNS hostnames** dan **Enable DNS resolution**.
3. Pastikan VPC bernama `lab-vpc` dan terdapat **dua route table private** terpisah (satu per AZ). Beri nama agar mudah dikenali: `rtb-private-A`, `rtb-private-B`.

### Tahap 2 — Security Group Chaining

Buat 5 Security Group di `lab-vpc`:

| Nama | Inbound | Source | Fungsi |
| --- | --- | --- | --- |
| `SG-ALB` | HTTP 80 (dan HTTPS 443 opsional) | `0.0.0.0/0` | Menerima trafik dari Amplify/Internet |
| `SG-NAT` | All traffic | `10.0.0.0/16` | Mengizinkan trafik dari private subnet untuk di-NAT |
| `SG-EC2` | HTTP 80 | `SG-ALB` | Backend hanya menerima dari ALB |
| `SG-EFS` | NFS 2049 | `SG-EC2` | Hanya backend yang boleh mount EFS |
| `SG-RDS` | MYSQL/Aurora 3306 | `SG-EC2` | Database hanya untuk backend |

### Tahap 3 — NAT Instance 1 & 2

1. **EC2 → Launch instances** (NAT-Instance-1):
   - AMI **Amazon Linux 2023**, tipe **`t3.micro`**
   - Key pair: *Proceed without a key pair*
   - VPC `lab-vpc`, subnet **Public-Subnet-A**, **Auto-assign public IP = Enable**, SG `SG-NAT`
   - **Advanced details → User data**: tempel isi [`scripts/nat-user-data.sh`](scripts/nat-user-data.sh)
2. Ulangi untuk **NAT-Instance-2** di **Public-Subnet-B**.
3. **Wajib — nonaktifkan Source/Destination Check** pada kedua NAT: *Actions → Networking → Change source/destination check → Stop*.
4. **Route tables:** `rtb-private-A` → tambah `0.0.0.0/0` target **Instance NAT-Instance-1**; `rtb-private-B` → `0.0.0.0/0` target **NAT-Instance-2**.

### Tahap 4 — Amazon EFS

1. **EFS → Create file system → Customize**: nama `lab-efs-shared`, mode **Regional**.
2. Network: VPC `lab-vpc`, mount target **hanya** di Private-Subnet-A dan Private-Subnet-B dengan SG `SG-EFS`.
3. Catat **File System ID** (contoh `fs-0123456789abcdef0`).

### Tahap 5 — Amazon RDS (MySQL, Single-AZ)

1. **RDS → Subnet groups → Create**: `lab-rds-subnet-group`, VPC `lab-vpc`, AZ `us-west-2a` & `us-west-2b`, pilih kedua **private subnet** (10.0.11.0/24 dan 10.0.12.0/24).
2. **Create database**: Engine **MySQL**, template **Free tier**/Sandbox (pastikan **Single-AZ**), identifier `lab-rds-mysql`, master user `admin`, password (**huruf & angka saja**, mis. `LabAws2026Secure`), kelas `db.t3.micro` atau `db.t4g.micro`, VPC `lab-vpc`, subnet group `lab-rds-subnet-group`, **Public access = No**, SG `SG-RDS`, AZ `us-west-2b`, *Initial database name* `labdb`.
3. Setelah status **Available**, catat **Endpoint** (tab *Connectivity & security*).

### Tahap 6 — ALB dan Target Group

1. **Target Groups → Create**: tipe *Instances*, nama `lab-tg-web`, HTTP 80, VPC `lab-vpc`, health check path `/health`.
2. **Load Balancers → Create → Application Load Balancer**: `lab-alb-web`, *Internet-facing*, VPC `lab-vpc`, **Public-Subnet-A & B**, SG `SG-ALB`, listener HTTP 80 → `lab-tg-web`.
3. Catat **DNS name** ALB.

### Tahap 7 — Launch Template dan Auto Scaling Group

1. **Launch Templates → Create**: `lab-lt-web`, AMI Amazon Linux 2023, **`t3.micro`**, SG `SG-EC2`.
2. **Advanced details → User data**: tempel isi [`scripts/app-user-data.sh`](scripts/app-user-data.sh), lalu **ganti 3 nilai di bagian atas**: `EFS_ID`, `DB_HOST`, `DB_PASS`.
3. **Auto Scaling Groups → Create**: `lab-asg-web`, template `lab-lt-web`, VPC `lab-vpc` dengan **Private-Subnet-A & B**, attach ke `lab-tg-web`, aktifkan **ELB health checks**, Desired = 2, Min = 2, Max = 4, **Automatic scaling** pilih Target tracking scaling policy, Metric type pilih Avearge CPU Utilization (10 minutes) dengan Target value: 90.
4. ⚠️ **Health check grace period = 1000 detik** (default 300 sering tidak cukup untuk instalasi paket di `t3.micro` sehingga instance diganti berulang).

### Tahap 8 — SNS dan EventBridge

1. **SNS**: Topic *Standard* `lab-asg-alerts` → Subscription protokol **Email** → klik **Confirm subscription** di email.
2. **EventBridge**: Rule `lab-asg-monitor-rule` pada *default* event bus; source *AWS services* → *Auto Scaling* → *Instance Launch and Terminate*; target SNS topic `lab-asg-alerts`.

> Email berisi JSON mentah event ASG. Itu normal.

### Tahap 9 — Frontend di AWS Amplify

1. **Amplify → Create new app → Deploy without Git** → nama `lab-frontend-app` → unggah `frontend.zip` → *Save and deploy*.
2. **Hosting → Rewrites and redirects → Manage redirects**, tambahkan:

   | Source | Target | Type |
   | --- | --- | --- |
   | `/api/<*>` | `http://<DNS-ALB-ANDA>/<*>` | `200 (Rewrite)` |

   Rewrite ini mencegah masalah *Mixed Content* (HTTPS → HTTP) dan CORS.

---

## 5. Skenario Pengujian

| # | Uji | Cara | Hasil yang diharapkan |
| --- | --- | --- | --- |
| 1 | NAT & Load Balancing | Buka URL Amplify, klik **Refresh Server Info** beberapa kali | RDS & EFS berstatus OK; Instance ID/AZ bergantian antara `us-west-2a` dan `us-west-2b` |
| 2 | Amazon RDS | Isi Buku Tamu → **Simpan ke RDS** | Catatan tersimpan, tetap tampil walau dilayani AZ lain |
| 3 | Amazon EFS | Tulis beberapa entri di Log Bersama | Entri dari AZ a dan b muncul dalam satu file |
| 4 | Self-healing & notifikasi | *Terminate* satu EC2 aplikasi | ASG meluncurkan pengganti dalam 1–2 menit; email SNS diterima |

---

## 6. Troubleshooting

| Gejala | Kemungkinan penyebab | Solusi |
| --- | --- | --- |
| Instance ASG terus diganti (launch → terminate berulang) | User data belum selesai saat grace period habis | Grace period 600 detik; jangan tambahkan `dnf update` |
| Target Group **unhealthy** | Instance belum selesai boot, atau `SG-EC2` tidak mengizinkan `SG-ALB` di port 80 | Tunggu 3–5 menit; cek SG; cek log (di bawah) |
| `pip install` / `dnf` gagal atau *timeout* | NAT belum bekerja | Cek Source/Dest Check **dimatikan**, route private → NAT instance, `SG-NAT` menerima `10.0.0.0/16`, NAT punya public IP |
| `rds_connected: false` | SG/endpoint/password salah | `SG-RDS` harus menerima 3306 dari `SG-EC2`; cek `DB_HOST` & `DB_PASS` |
| Error autentikasi `caching_sha2_password` | `cryptography` tidak terpasang | Sudah termasuk di user data V4 |
| `efs_ready: false` | Mount gagal | `SG-EFS` terima 2049 dari `SG-EC2`; mount target ada di kedua private subnet; ID EFS benar |
| Dashboard "Gagal menghubungi backend" | Rewrite Amplify salah | Periksa target `http://<DNS-ALB>/<*>` dan tipe **200 (Rewrite)** |

**Melihat log boot instance** (tanpa SSH): EC2 → pilih instance → *Actions → Monitor and troubleshoot → Get system log*. Di dalam instance, log user data ada di `/var/log/user-data.log` (akses via Session Manager jika diperlukan).

---

## 7. Clean-Up Resource (Wajib)

Hapus berurutan agar tidak ada tagihan/penggunaan kredit tersisa:

1. **Amplify** — hapus `lab-frontend-app`.
2. **EventBridge & SNS** — hapus rule `lab-asg-monitor-rule`, subscription, dan topic `lab-asg-alerts`.
3. **ASG & Launch Template** — hapus `lab-asg-web` (tunggu semua EC2 *Terminated*), lalu `lab-lt-web`.
4. **NAT Instance 1 & 2** — *Terminate instance*.
5. **ALB & Target Group** — hapus `lab-alb-web` dan `lab-tg-web`.
6. **RDS** — hapus `lab-rds-mysql` (hilangkan centang *final snapshot* & *retain automated backups*), lalu `lab-rds-subnet-group`.
7. **EFS** — hapus `lab-efs-shared`.
8. **VPC** — hapus `lab-vpc`. Pastikan tidak ada **Elastic IP** tersisa (VPC → Elastic IPs) dan tidak ada **NAT Gateway**.

> Pada akun Free plan, kredit habis atau masa 6 bulan lewat berarti akun ditutup, jadi jangan membiarkan resource berjalan.

---


> **Jika mengubah `backend/app.py`**, jalankan `bash scripts/build-user-data.sh` agar `app-user-data.sh` ikut diperbarui.

---