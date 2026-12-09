# Praktikum AWS: Arsitektur Web High-Availability (Multi-AZ)

Membangun aplikasi web berbasis **Python Flask + HTML/JavaScript** yang tersebar di **dua Availability Zone (Multi-AZ)** menggunakan prinsip **High Availability**, **Security Group Chaining**, **Zero Public IP untuk Backend**, dan **100% ramah Free Tier / anggaran pelajar**.

| Informasi | Detail |
| --- | --- |
| **Region Wajib** | **US West (Oregon) `us-west-2`** (AZ `us-west-2a` & `us-west-2b`) |
| **Frontend** | AWS Amplify (Hosting Statis HTTPS) |
| **Penghubung HTTPS** | Amazon API Gateway (HTTP API) — jembatan HTTPS → ALB HTTP |
| **Backend** | EC2 `t3.micro` (Amazon Linux 2023 + Python Flask + Gunicorn) dalam Auto Scaling Group |
| **Database & Storage** | Amazon RDS MySQL (Single-AZ) & Amazon EFS (Regional, Multi-AZ Mount) |
| **Monitoring** | Amazon EventBridge + Amazon SNS (Email Alert) |

## Daftar Isi

1. [Ringkasan Arsitektur dan Alur Trafik](#1-ringkasan-arsitektur-dan-alur-trafik)
2. [Layanan yang Digunakan & Catatan Biaya Pelajar](#2-layanan-yang-digunakan--catatan-biaya-pelajar)
3. [Prasyarat & Struktur Repository](#3-prasyarat--struktur-repository)
4. [Langkah Implementasi (Tahap 1–9)](#4-langkah-implementasi-tahap-19)
   - [Tahap 1 — VPC Multi-AZ (tanpa NAT Gateway)](#tahap-1--vpc-multi-az-tanpa-nat-gateway)
   - [Tahap 2 — Security Group Chaining (5 SG)](#tahap-2--security-group-chaining)
   - [Tahap 3 — NAT Instance 1 & 2](#tahap-3--nat-instance-1--2)
   - [Tahap 4 — Amazon EFS](#tahap-4--amazon-efs)
   - [Tahap 5 — Amazon RDS MySQL (Single-AZ)](#tahap-5--amazon-rds-mysql-single-az)
   - [Tahap 6 — Application Load Balancer & Target Group](#tahap-6--application-load-balancer-dan-target-group)
   - [Tahap 7 — Launch Template & Auto Scaling Group](#tahap-7--launch-template-dan-auto-scaling-group)
   - [Tahap 8 — Amazon SNS & EventBridge](#tahap-8--amazon-sns-dan-eventbridge)
   - [Tahap 9 — Penghubung Frontend–Backend & AWS Amplify](#tahap-9--penghubung-frontendbackend--aws-amplify)
5. [Skenario Pengujian End-to-End](#5-skenario-pengujian-end-to-end)
6. [Troubleshooting Lengkap](#6-troubleshooting-lengkap)
7. [Clean-Up Resource (Wajib)](#7-clean-up-resource-wajib)

---

## 1. Ringkasan Arsitektur dan Alur Trafik

![Arsitektur Diagram](images/aws-multi-az-lab.jpeg)

> **Catatan gambar diagram:** Pada diagram di atas tertera ikon *NAT Gateway* & *T2*; di panduan lab ini sengaja diganti **NAT Instance (`t3.micro`)** agar biaya lab minimal untuk pelajar, serta ditambah **Amazon API Gateway (HTTP API)** sebagai jembatan HTTPS antara **AWS Amplify** dan **ALB**.

1. **Ingress (Frontend → API Gateway → ALB):**
   - Pengguna membuka dashboard statis di **AWS Amplify** (HTTPS).
   - Permintaan JavaScript ke `/api/...` diteruskan oleh aturan *200 (Rewrite)* Amplify ke **Amazon API Gateway (HTTP API)** yang menyediakan endpoint `https://*.execute-api.us-west-2.amazonaws.com`, lalu diteruskan ke **Application Load Balancer (ALB)** HTTP port 80 di Public Subnet.
   - *Kenapa butuh API Gateway?* Karena aturan *200 (Rewrite)* di AWS Amplify **wajib memakai target `https://`** (target `http://<DNS-ALB>` akan ditolak), dan memanggil `http://<DNS-ALB>` langsung dari browser akan diblokir oleh kebijakan *Mixed Content* (halaman HTTPS memanggil endpoint HTTP). API Gateway menyediakan endpoint HTTPS gratis tanpa perlu membeli domain atau sertifikat SSL.
2. **Distribusi Beban (Load Balancing):**
   - **ALB** membagi trafik secara bergantian (*round-robin*) ke instance EC2 backend (Flask + Gunicorn) di **Private Subnet A** (`us-west-2a`) dan **Private Subnet B** (`us-west-2b`) yang dikelola oleh **Auto Scaling Group (ASG)**.
3. **Egress (Akses Internet Keluar dari Private Subnet):**
   - Instance EC2 backend **tidak memiliki IP publik**. Saat boot (User Data), instance mengunduh paket OS (`dnf`) dan Python (`pip3`) keluar ke internet melalui **NAT Instance 1** (AZ a) atau **NAT Instance 2** (AZ b) di Public Subnet, lalu keluar melalui **Internet Gateway (IGW)**.
4. **Penyimpanan Bersama Lintas AZ:**
   - **Amazon RDS MySQL (Single-AZ, Private Subnet B):** Menyimpan tabel `notes` (Buku Tamu). Baik EC2 di AZ `a` maupun AZ `b` mengakses database yang sama.
   - **Amazon EFS (Regional, Mount Target di Private A & B):** Menyimpan `/mnt/efs/shared_log.txt`. Entri yang ditulis oleh EC2 di AZ `a` langsung terbaca oleh EC2 di AZ `b`.
5. **Event-Driven Monitoring:**
   - Setiap kejadian *Instance Launch* atau *Terminate* pada ASG ditangkap oleh **Amazon EventBridge**, lalu dikirim ke **Amazon SNS** sebagai notifikasi email.

```mermaid
flowchart LR
    U[Pengguna / Browser] --> AMP[AWS Amplify<br/>Frontend HTML/JS - HTTPS]
    AMP -- "/api/* (200 Rewrite HTTPS)" --> APIGW[Amazon API Gateway<br/>HTTP API - HTTPS]
    APIGW -- "HTTP :80" --> ALB
    subgraph VPC["VPC 10.0.0.0/16"]
        subgraph PUB["Public Subnet A & B"]
            ALB[Application Load Balancer]
            NAT1[NAT Instance 1<br/>t3.micro]
            NAT2[NAT Instance 2<br/>t3.micro]
        end
        subgraph PRIV["Private Subnet A & B"]
            EC2A[EC2 Flask - AZ a<br/>t3.micro]
            EC2B[EC2 Flask - AZ b<br/>t3.micro]
            EFS[(Amazon EFS<br/>Mount A & B)]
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

## 2. Layanan yang Digunakan & Catatan Biaya Pelajar

Semua komponen dipilih agar **biaya sekecil mungkin / masuk Free Tier** saat praktikum berlangsung, dan **wajib dihapus setelah selesai**:

| Layanan | Spesifikasi Lab | Status Biaya / Free Tier |
| --- | --- | --- |
| **VPC, Subnet, IGW, Route Table, SG** | 1 VPC, 4 Subnet, 2 Private RTB, 5 SG | **Gratis.** **Jangan** buat NAT Gateway atau Elastic IP menganggur. |
| **NAT Instance ×2** | EC2 `t3.micro` (Amazon Linux 2023) | Masuk jatah **Free Tier EC2** (750 jam/bulan akun Free Tier) atau memakai kredit Free Plan. Jauh lebih murah daripada NAT Gateway (~\$0.045/jam + data processing). |
| **EC2 Backend + ASG** | 2–4× `t3.micro` (Amazon Linux 2023) | ASG sendiri gratis; yang dihitung hanya instance `t3.micro`. Total 4 EC2 (2 NAT + 2 App) × durasi praktikum (±2–4 jam). |
| **Application Load Balancer** | 1 ALB (`lab-alb-web`) | Free Tier 750 jam/bulan + 15 LCU (atau kredit Free Plan). **Wajib hapus setelah lab.** |
| **Amazon RDS MySQL** | **Single-AZ** (`db.t4g.micro` / `db.t3.micro`), 20 GB `gp2` | Masuk Free Tier 750 jam/bulan + 20 GB storage (atau kredit Free Plan). **Jangan aktifkan Multi-AZ / Enhanced Monitoring / Read Replica.** |
| **Amazon EFS** | Regional, General Purpose, Bursting | Free Tier 5 GB/bulan (12 bulan pertama); data lab hanya beberapa KB. **Mount target hanya di Private Subnet.** |
| **Amazon API Gateway (HTTP API)** | 1 HTTP API (`lab-api-proxy`) | **Gratis** hingga **1 juta request/bulan** (Free Tier API Gateway 12 bulan pertama). *Alternatif jika sudah lewat 12 bulan:* gunakan **Amazon CloudFront** (**Always Free** 1 TB & 10 juta request/bulan selamanya — lihat [Tahap 9](#opsi-alternatif-2--amazon-cloudfront-always-free-selamanya)). |
| **AWS Amplify** | Static Hosting (deploy `.zip`) | **Gratis** dalam batas Free Tier (5 GB storage, 15 GB transfer keluar/bulan). |
| **EventBridge & SNS** | 1 Rule + 1 Standard Topic (Email) | **Always Free** untuk volume kecil / notifikasi email (1.000 email/bulan gratis). |

Sumber resmi (selalu cek versi terbaru): <https://aws.amazon.com/free/> · <https://aws.amazon.com/free/faqs/> · <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-free-tier-usage.html>

> 💡 **Akun AWS Free Plan vs Paid Plan:** Pada akun AWS baru yang memakai **Free Plan** (kredit \$100–\$200 berlaku hingga 6 bulan), pastikan semua layanan di atas berstatus *eligible* di halaman Billing/Free Tier, dan **selalu lakukan [Tahap 7 Clean-Up](#7-clean-up-resource-wajib)** segera setelah praktikum selesai agar kredit tidak habis terpakai resource yang menganggur.
>
> **Catatan Produksi:** NAT Instance digunakan khusus untuk menekan biaya lab pelajar. Di lingkungan produksi nyata, AWS merekomendasikan **NAT Gateway** (fully managed, bandwidth tinggi, tanpa maintenance OS).

---

## 3. Prasyarat & Struktur Repository

### Prasyarat
- Akun AWS aktif (disarankan Region **US West (Oregon) `us-west-2`** sesuai langkah lab).
- **Clone repository** dan buat paket `frontend.zip`:
  ```bash
  git clone https://github.com/Novazi99/aws-lab.git
  cd aws-lab/aws-multi-az-lab
  bash scripts/package-frontend.sh      # menghasilkan frontend.zip
  ```
  > **Tanpa terminal (Windows/Mac GUI):** kompres file `frontend/index.html` menjadi `frontend.zip`. Pastikan `index.html` berada tepat di **root** file `.zip` (bukan di dalam folder `frontend/index.html`).

### Struktur File Penting
```text
aws-multi-az-lab/
├── README.md                     # Panduan praktikum lengkap (file ini)
├── backend/
│   ├── app.py                    # Aplikasi Flask (/health, /info, /notes, /efs-log)
│   └── requirements.txt          # flask, pymysql, gunicorn, cryptography
├── frontend/
│   └── index.html                # Dashboard HTML + JS (API_BASE + apiFetch)
├── images/
│   └── aws-multi-az-lab.jpeg     # Diagram arsitektur lab
└── scripts/
    ├── nat-user-data.sh          # Script setup NAT Instance (iptables + IP forwarding)
    ├── app-user-data.sh          # Script setup EC2 Backend (otomatis dibuat dari app.py)
    ├── build-user-data.sh        # Generator app-user-data.sh dari backend/app.py
    └── package-frontend.sh       # Pembuat frontend.zip untuk upload ke Amplify
```

---

## 4. Langkah Implementasi (Tahap 1–9)

> ⚠️ Pastikan di pojok kanan atas AWS Console region terpilih adalah **Oregon (`us-west-2`)** sebelum memulai setiap tahap!

### Tahap 1 — VPC Multi-AZ (tanpa NAT Gateway)

Rancangan jaringan VPC `10.0.0.0/16`:

| Subnet | AZ | CIDR | Route `0.0.0.0/0` |
| --- | --- | --- | --- |
| Public Subnet A | `us-west-2a` | `10.0.1.0/24` | Internet Gateway (`igw-...`) |
| Public Subnet B | `us-west-2b` | `10.0.2.0/24` | Internet Gateway (`igw-...`) |
| Private Subnet A | `us-west-2a` | `10.0.11.0/24` | **NAT-Instance-1** (diisi di Tahap 3) |
| Private Subnet B | `us-west-2b` | `10.0.12.0/24` | **NAT-Instance-2** (diisi di Tahap 3) |

**Langkah di AWS Console:**
1. Buka **VPC → Your VPCs → Create VPC**, pilih **VPC and more**.
2. **Name tag auto-generation:** `lab` (akan otomatis menamai VPC menjadi `lab-vpc`).
3. **IPv4 CIDR block:** `10.0.0.0/16`.
4. **Number of Availability Zones (AZs):** `2` (pastikan `us-west-2a` dan `us-west-2b`).
5. **Number of public subnets:** `2` · **Number of private subnets:** `2`.
6. **NAT gateways ($):** **`None`** *(wajib None agar tidak kena biaya NAT Gateway!)*.
7. **VPC endpoints:** **`None`**.
8. Klik panah **Customize subnets CIDR blocks** dan isi persis:
   - Public subnet 1 (`us-west-2a`): `10.0.1.0/24`
   - Public subnet 2 (`us-west-2b`): `10.0.2.0/24`
   - Private subnet 1 (`us-west-2a`): `10.0.11.0/24`
   - Private subnet 2 (`us-west-2b`): `10.0.12.0/24`
9. Di **DNS options**, pastikan **Enable DNS hostnames** dan **Enable DNS resolution** **dicentang** *(wajib untuk mount EFS lewat DNS)*.
10. Klik **Create VPC**.
11. **Penting — Pisahkan 2 Private Route Table:**
    Saat memilih *NAT gateways: None*, AWS sering membuat **1 route table private saja** yang dipakai bersama oleh kedua subnet private. Padahal kita punya **2 NAT Instance di AZ berbeda**, sehingga **harus ada 2 route table private terpisah**:
    - Buka **VPC → Route tables** dan filter VPC `lab-vpc`.
    - Cek tab **Subnet associations** pada route table private yang dibuat otomatis:
      - Jika hanya ada 1 route table private yang mengikat `10.0.11.0/24` dan `10.0.12.0/24` sekaligus:
        1. Ubah namanya menjadi **`rtb-private-A`**, lalu **Edit subnet associations** dan pastikan **hanya** `lab-subnet-private1-us-west-2a` (`10.0.11.0/24`) yang tercentang → **Save**.
        2. Klik **Create route table**: beri nama **`rtb-private-B`**, pilih VPC `lab-vpc` → **Create**.
        3. Pada `rtb-private-B`, buka tab **Subnet associations → Edit subnet associations**, centang `lab-subnet-private2-us-west-2b` (`10.0.12.0/24`) → **Save**.
      - Jika AWS sudah membuatkan 2 route table private terpisah, cukup beri nama **`rtb-private-A`** (untuk `10.0.11.0/24`) dan **`rtb-private-B`** (untuk `10.0.12.0/24`).

---

### Tahap 2 — Security Group Chaining

Buka **VPC → Security groups → Create security group** dan buat **5 Security Group** berikut di dalam VPC **`lab-vpc`** (biarkan *Outbound rules* default `All traffic 0.0.0.0/0`):

| Nama SG | Inbound Type / Port | Source | Fungsi |
| --- | --- | --- | --- |
| `SG-ALB` | `HTTP` (80) & `HTTPS` (443, opsional) | `0.0.0.0/0` | Menerima trafik web dari API Gateway / Internet |
| `SG-NAT` | `All traffic` | `10.0.0.0/16` | Mengizinkan trafik keluar dari seluruh VPC (Private Subnet) untuk di-NAT |
| `SG-EC2` | `HTTP` (80) | **`SG-ALB`** *(pilih ID Security Group `SG-ALB`)* | Backend hanya menerima trafik dari ALB (tidak bisa diakses langsung dari internet) |
| `SG-EFS` | `NFS` (2049) | **`SG-EC2`** *(pilih ID Security Group `SG-EC2`)* | Hanya EC2 backend yang boleh me-mount EFS |
| `SG-RDS` | `MYSQL/Aurora` (3306) | **`SG-EC2`** *(pilih ID Security Group `SG-EC2`)* | Hanya EC2 backend yang boleh mengakses database RDS |

---

### Tahap 3 — NAT Instance 1 & 2

Kita membuat 2 NAT Instance ringan (`t3.micro`) di masing-masing Public Subnet agar setiap AZ punya jalur egress sendiri.

1. **EC2 → Instances → Launch instances** untuk **`NAT-Instance-1`**:
   - **Name:** `NAT-Instance-1`
   - **AMI:** **Amazon Linux 2023 AMI** (64-bit x86)
   - **Instance type:** **`t3.micro`**
   - **Key pair:** *Proceed without a key pair*
   - **Network settings → Edit:**
     - **VPC:** `lab-vpc`
     - **Subnet:** **`lab-subnet-public1-us-west-2a` (`10.0.1.0/24`)**
     - **Auto-assign public IP:** **`Enable`** *(wajib!)*
     - **Firewall (security groups):** *Select existing security group* → pilih **`SG-NAT`**
   - **Advanced details → User data:** tempel seluruh isi file [`scripts/nat-user-data.sh`](scripts/nat-user-data.sh).
   - Klik **Launch instance**.
2. Ulangi langkah yang sama untuk **`NAT-Instance-2`**, dengan perbedaan:
   - **Name:** `NAT-Instance-2`
   - **Subnet:** **`lab-subnet-public2-us-west-2b` (`10.0.2.0/24`)**
3. **⚠️ WAJIB — Matikan Source/Destination Check pada KEDUA NAT Instance:**
   Secara default EC2 menolak paket yang alamat asal/tujuannya bukan IP dirinya sendiri. Tanpa langkah ini, EC2 di Private Subnet **tidak akan bisa akses internet**.
   - Di **EC2 → Instances**, centang `NAT-Instance-1` → **Actions → Networking → Change source/destination check** → centang **Stop** → **Save**.
   - Ulangi persis untuk `NAT-Instance-2`.
4. **Arahkan Route Table Private ke masing-masing NAT Instance:**
   - Buka **VPC → Route tables → pilih `rtb-private-A`** → tab **Routes → Edit routes → Add route**:
     - Destination: `0.0.0.0/0`
     - Target: pilih **Instance** → ketik/pilih **`NAT-Instance-1`** → **Save changes**.
   - Buka **`rtb-private-B`** → tab **Routes → Edit routes → Add route**:
     - Destination: `0.0.0.0/0`
     - Target: pilih **Instance** → ketik/pilih **`NAT-Instance-2`** → **Save changes**.

---

### Tahap 4 — Amazon EFS

1. Buka **EFS → Create file system**, lalu klik tombol **Customize** *(jangan langsung Create agar bisa atur VPC dan Security Group)*.
2. **Step 1 (File system settings):**
   - **Name:** `lab-efs-shared`
   - **Availability and durability:** **Regional**
   - Biarkan pengaturan lain default (General Purpose, Bursting, Enable encryption) → **Next**.
3. **Step 2 (Network access):**
   - **VPC:** `lab-vpc`
   - Pada bagian **Mount targets**: pastikan mount target **hanya** ada di:
     - `us-west-2a` → Subnet **`lab-subnet-private1-us-west-2a` (`10.0.11.0/24`)** → Security group **`SG-EFS`** *(hapus `default` SG!)*
     - `us-west-2b` → Subnet **`lab-subnet-private2-us-west-2b` (`10.0.12.0/24`)** → Security group **`SG-EFS`** *(hapus `default` SG!)*
   - Klik **Next → Next → Create**.
4. Catat **File system ID** (contoh: `fs-0123456789abcdef0`) — akan dipakai di Tahap 7.

---

### Tahap 5 — Amazon RDS MySQL (Single-AZ)

1. **Buat DB Subnet Group:**
   - Buka **RDS → Subnet groups → Create DB subnet group**.
   - **Name:** `lab-rds-subnet-group` · **Description:** `Private subnets for lab RDS`
   - **VPC:** `lab-vpc`
   - **Availability Zones:** centang `us-west-2a` dan `us-west-2b`
   - **Subnets:** centang **kedua subnet private** (`10.0.11.0/24` dan `10.0.12.0/24`) → **Create**.
2. **Buat Database MySQL:**
   - Buka **RDS → Databases → Create database**.
   - **Creation method:** `Standard create`
   - **Engine type:** `MySQL`
   - **Templates:** pilih **`Free tier`** *(atau `Sandbox`; pastikan **Single-AZ**, **JANGAN** pilih Multi-AZ DB Cluster / Multi-AZ DB Instance)*.
   - **DB instance identifier:** `lab-rds-mysql`
   - **Master username:** `admin`
   - **Credentials management:** `Self managed`, **Master password:** isi password **HURUF & ANGKA SAJA** (mis. `LabAws2026Secure`). *(Jangan pakai simbol seperti `$`, `"`, atau `!` karena akan dimasukkan ke heredoc shell di User Data.)*
   - **Instance configuration:** Burstable classes → **`db.t4g.micro`** (atau `db.t3.micro`).
   - **Storage:** `20` GiB (`gp2` atau `gp3`), hilangkan centang *Enable storage autoscaling* jika ingin mencegah ekspansi berbayar.
   - **Connectivity:**
     - **VPC:** `lab-vpc`
     - **DB subnet group:** `lab-rds-subnet-group`
     - **Public access:** **`No`**
     - **VPC security group:** *Choose existing* → pilih **`SG-RDS`** *(hapus `default` SG!)*
     - **Availability Zone:** `us-west-2b`
   - **Additional configuration (WAJIB DIBUKA!):**
     - **Initial database name:** **`labdb`** *(jika dikosongkan, backend akan error `Unknown database 'labdb'`)*.
     - Matikan opsi berbayar opsional jika muncul (seperti *Enhanced monitoring* / *Performance Insights*).
   - Klik **Create database**.
3. Tunggu ±5–10 menit hingga status menjadi **Available**, lalu buka database `lab-rds-mysql` → tab **Connectivity & security** → catat **Endpoint** (mis. `lab-rds-mysql.xxxxxxxx.us-west-2.rds.amazonaws.com`).
   *(Sambil menunggu RDS selesai dibuat, Anda bisa langsung mengerjakan Tahap 6, 8, dan 9A terlebih dahulu.)*

---

### Tahap 6 — Application Load Balancer dan Target Group

1. **Target Group:**
   - Buka **EC2 → Target Groups → Create target group**.
   - **Target type:** `Instances`
   - **Target group name:** `lab-tg-web`
   - **Protocol : Port:** `HTTP` : `80` · **IP address type:** `IPv4`
   - **VPC:** `lab-vpc`
   - **Health checks → Health check path:** **`/health`** *(penting: path `/health` selalu mengembalikan 200 OK bahkan jika RDS/EFS sempat restart, sehingga ASG tidak membuang instance sehat)*.
   - Klik **Next** → **jangan** register target manual (ASG yang akan mendaftarkan EC2) → **Create target group**.
2. **Application Load Balancer (ALB):**
   - Buka **EC2 → Load Balancers → Create load balancer → Application Load Balancer → Create**.
   - **Load balancer name:** `lab-alb-web`
   - **Scheme:** **`Internet-facing`** · **IP address type:** `IPv4`
   - **Network mapping:** VPC `lab-vpc`, centang **`us-west-2a`** (pilih **`10.0.1.0/24` Public Subnet A**) dan **`us-west-2b`** (pilih **`10.0.2.0/24` Public Subnet B**). *(Jangan pilih Private Subnet untuk ALB Internet-facing!)*
   - **Security groups:** pilih **`SG-ALB`** *(hapus `default` SG!)*.
   - **Listeners and routing:** Protocol `HTTP` Port `80` → Default action *Forward to* **`lab-tg-web`**.
   - Klik **Create load balancer**.
3. Catat **DNS name** ALB (mis. `lab-alb-web-123456789.us-west-2.elb.amazonaws.com`).

---

### Tahap 7 — Launch Template dan Auto Scaling Group

> ⚠️ Pastikan **RDS (`lab-rds-mysql`) sudah berstatus `Available`** dan **EFS Mount Targets di kedua subnet sudah `Available`** sebelum membuat ASG agar EC2 pertama langsung berhasil mount EFS dan koneksi ke DB.

1. **Launch Template:**
   - Buka **EC2 → Launch Templates → Create launch template**.
   - **Launch template name:** `lab-lt-web`
   - **AMI:** **Amazon Linux 2023 AMI** (64-bit x86)
   - **Instance type:** **`t3.micro`**
   - **Key pair:** *Don't include in launch template*
   - **Network settings:**
     - **Security groups:** pilih **`SG-EC2`** *(kosongkan Subnet di sini karena subnet diatur oleh ASG)*.
   - **Advanced details → User data:**
     - Tempel seluruh isi [`scripts/app-user-data.sh`](scripts/app-user-data.sh).
     - **Ganti 3 nilai di baris paling atas** dengan data lab Anda:
       ```bash
       EFS_ID="fs-0123456789abcdef0"
       DB_HOST="lab-rds-mysql.xxxxxxxx.us-west-2.rds.amazonaws.com"
       DB_PASS="LabAws2026Secure"
       ```
   - Klik **Create launch template**.
2. **Auto Scaling Group (ASG):**
   - Buka **EC2 → Auto Scaling Groups → Create Auto Scaling group**.
   - **Step 1:** Name **`lab-asg-web`**, Launch template **`lab-lt-web`** (Version `Latest`) → **Next**.
   - **Step 2 (Network):** VPC **`lab-vpc`**, Availability Zones and subnets pilih **`lab-subnet-private1-us-west-2a` (`10.0.11.0/24`)** dan **`lab-subnet-private2-us-west-2b` (`10.0.12.0/24`)** → **Next**.
   - **Step 3 (Integrations & Health checks):**
     - **Load balancing:** *Attach to an existing load balancer* → *Choose from your load balancer target groups* → pilih **`lab-tg-web`**.
     - **Health checks:** centang **Turn on Elastic Load Balancing health checks**.
     - ⚠️ **Health check grace period:** ubah dari `300` menjadi **`1000`** detik! *(Sangat penting: `t3.micro` butuh ~3–5 menit untuk `dnf install`, `pip3 install`, dan mount EFS lewat NAT Instance; grace period `300` sering habis sebelum aplikasi siap sehingga ASG men-terminate instance berulang-ulang.)*
     - Klik **Next**.
   - **Step 4 (Group size & Scaling):**
     - **Desired capacity:** `2` · **Min desired capacity:** `2` · **Max desired capacity:** `4`
     - **Automatic scaling:** pilih *Target tracking scaling policy* → Metric type: **`Average CPU utilization`** → Target value: **`90`** *(Instance warmup default `300`s atau samakan)*.
     - Klik **Next → Next → Next → Create Auto Scaling group**.
3. Tunggu ±3–5 menit, lalu cek **EC2 → Target Groups → `lab-tg-web` → tab Targets**: pastikan muncul **2 instance** (1 di `us-west-2a`, 1 di `us-west-2b`) dengan status **`Healthy`**.

---

### Tahap 8 — Amazon SNS dan EventBridge

1. **Amazon SNS (Notifikasi Email):**
   - Buka **SNS → Topics → Create topic**.
   - **Type:** `Standard` · **Name:** `lab-asg-alerts` → **Create topic**.
   - Di dalam topic `lab-asg-alerts`, klik **Create subscription**:
     - **Protocol:** `Email`
     - **Endpoint:** masukkan alamat email aktif Anda → **Create subscription**.
   - **Buka kotak masuk email Anda** dan klik tautan **Confirm subscription** *(jika belum dikonfirmasi, email tidak akan pernah masuk)*.
2. **Amazon EventBridge:**
   - Buka **Amazon EventBridge → Rules → Create rule**.
   - **Name:** `lab-asg-monitor-rule` · **Event bus:** `default` · **Rule type:** *Rule with an event pattern* → **Next**.
   - **Event source:** *AWS events or EventBridge partner events*
   - **Event pattern:**
     - Event source: `AWS services`
     - AWS service: `Auto Scaling`
     - Event type: `Instance Launch and Terminate` → **Next**.
   - **Target:** *AWS service* → **SNS topic** → pilih **`lab-asg-alerts`** → **Next → Next → Create rule**.
   *(Catatan: Jika membuat rule via Console, AWS otomatis menambahkan izin publish EventBridge ke Access Policy SNS; email yang diterima berupa JSON mentah event ASG dan itu normal.)*

---

### Tahap 9 — Penghubung Frontend–Backend & AWS Amplify

Karena **AWS Amplify `200 (Rewrite)` hanya mendukung target `https://`** (target `http://<DNS-ALB>` akan ditolak), kita memasang **Amazon API Gateway (HTTP API)** sebagai jembatan HTTPS gratis di depan ALB sebelum menghubungkannya ke Amplify.

#### Tahap 9A — Amazon API Gateway (HTTP API)

1. Buka **API Gateway → Create API** → pada kartu **HTTP API** klik **Build**.
2. **Integrations:** klik **Add integration**:
   - **Integration type:** `HTTP`
   - **Method:** `ANY`
   - **URL endpoint:** `http://<DNS-ALB-ANDA>/{proxy}`
     *(Contoh: `http://lab-alb-web-123456789.us-west-2.elb.amazonaws.com/{proxy}` — wajib ada `/{proxy}` di akhir dan tanpa garis miring ganda `//`.)*
3. **API name:** `lab-api-proxy` → **Next**.
4. **Configure routes:**
   - **Method:** `ANY`
   - **Resource path:** `/{proxy+}`
   - **Integration target:** pastikan terpilih integrasi HTTP yang baru dibuat → **Next**.
5. **Define stages:** biarkan stage default **`$default`** dengan **Auto-deploy** aktif → **Next → Create**.
6. Di halaman API `lab-api-proxy`, salin **Invoke URL** (contoh: `https://abc123def4.execute-api.us-west-2.amazonaws.com`, **tanpa** `/` di akhir).
7. **Uji cepat langsung di browser:** buka `https://<api-id>.execute-api.us-west-2.amazonaws.com/info`. Jika backend sehat, browser langsung menampilkan JSON berisi `instance_id`, `availability_zone`, `rds_connected: true`, dan `efs_ready: true`.

#### Tahap 9B — Frontend di AWS Amplify

1. Buka **AWS Amplify → Create new app → Deploy without Git → Next**.
2. **App name:** `lab-frontend-app` · **Branch name:** `main` (atau biarkan default).
3. Pilih **Drag and drop** → unggah file **`frontend.zip`** (yang sudah dibuat di [Bagian 3](#3-prasyarat--struktur-repository)) → **Save and deploy**.
4. Setelah status deployment hijau, buka menu **Hosting → Rewrites and redirects → Manage redirects** (atau **Edit**).
5. Tambahkan rule baru di **baris paling atas**:

   | Source address | Target address | Type |
   | --- | --- | --- |
   | `/api/<*>` | `https://<api-id>.execute-api.us-west-2.amazonaws.com/<*>` | `200 (Rewrite)` |

   > ⚠️ **Periksa 3 hal ini agar tidak error:**
   > 1. Target wajib diawali `https://` dan **tidak boleh ada garis miring ganda** (salah: `...amazonaws.com//<*>`, benar: `...amazonaws.com/<*>`).
   > 2. Rule `/api/<*>` **wajib berada di baris paling atas** di atas rule *catch-all* SPA (`/<*> -> /index.html`), jika ada.
   > 3. Klik **Save**.

6. Buka URL domain Amplify Anda (contoh: `https://main.dxxxxxxxxxxxx.amplifyapp.com`).

#### Opsi Alternatif 1 — Tanpa Amplify Rewrite (`API_BASE` Langsung)
Jika Anda tidak ingin memakai aturan *Rewrites and redirects* di Amplify, buka [`frontend/index.html`](frontend/index.html) baris `const API_BASE = "/api";`, ganti menjadi **Invoke URL** HTTPS API Gateway (tanpa `/` di akhir):
```js
const API_BASE = "https://abc123def4.execute-api.us-west-2.amazonaws.com";
```
Lalu jalankan `bash scripts/package-frontend.sh` dan unggah ulang `frontend.zip` ke Amplify. Backend (`app.py`) sudah mengaktifkan header CORS dan `Cache-Control: no-store` sehingga langsung bekerja.

#### Opsi Alternatif 2 — Amazon CloudFront (Always Free Selamanya)
Jika kuota Free Tier 12 bulan API Gateway sudah habis di akun lama, Anda dapat mengganti Tahap 9A dengan **Amazon CloudFront** (**Always Free**: 1 TB transfer & 10 juta request HTTP/HTTPS per bulan):
1. Buat **CloudFront Distribution** dengan **Origin domain** = `<DNS-ALB-ANDA>`, **Protocol** = `HTTP only` (Port 80).
2. **Default cache behavior:** *Viewer protocol policy* = `Redirect HTTP to HTTPS`, *Allowed HTTP methods* = `GET, HEAD, OPTIONS, PUT, POST, PATCH, DELETE`, *Cache policy* = **`CachingDisabled`**, *Origin request policy* = **`AllViewer`**.
3. Gunakan domain HTTPS CloudFront (`https://dxxxxxxxx.cloudfront.net/<*>`) sebagai target `200 (Rewrite)` di Amplify.

---

## 5. Skenario Pengujian End-to-End

### A. Uji Cepat Endpoint (Opsional via Terminal / Browser)
1. **Langsung ke ALB (HTTP):** `curl -s http://<DNS-ALB>/info` → harus mengembalikan JSON `rds_connected: true`, `efs_ready: true`.
2. **Via API Gateway (HTTPS):** `curl -s https://<api-id>.execute-api.us-west-2.amazonaws.com/info` → harus mengembalikan JSON yang sama.
3. **Via Amplify Rewrite (HTTPS):** `curl -s https://<domain-amplify>/api/info` → harus mengembalikan JSON yang sama dan header `Cache-Control: no-store`.

### B. Uji Lengkap di Dashboard Web (`https://<domain-amplify>`)

| # | Skenario | Cara Pengujian | Hasil yang Diharapkan |
| --- | --- | --- | --- |
| 1 | **NAT & Load Balancing Multi-AZ** | Buka URL Amplify. Klik **Refresh Server Info (Uji Pindah AZ)** 5–6 kali. | `Koneksi Amazon RDS` = **Terhubung (OK)**, `Mount Amazon EFS` = **Mounted (OK)**; nilai `Availability Zone` dan `EC2 Instance ID` bergantian antara `us-west-2a` dan `us-west-2b`. |
| 2 | **Amazon RDS (Data Persisten Lintas AZ)** | Isi **Nama Peserta** & pesan pada Buku Tamu → klik **Simpan ke RDS**. Lalu klik **Refresh Server Info** hingga pindah ke AZ lain dan reload halaman. | Pesan tersimpan (HTTP 201), tertera AZ/Instance pemroses, dan tetap muncul saat dilayani oleh AZ yang berbeda. |
| 3 | **Amazon EFS (Shared File System Lintas AZ)** | Tulis teks pada **Log Bersama Lintas AZ** → klik **Tulis ke EFS** beberapa kali saat backend berganti AZ. | Entri log dari `us-west-2a` dan `us-west-2b` muncul berurutan di dalam kotak log yang sama. |
| 4 | **Self-Healing ASG & Notifikasi SNS** | Buka **EC2 → Instances**, pilih salah satu EC2 backend ASG, lalu klik **Instance state → Terminate instance**. | ASG mendeteksi instance *unhealthy/terminated* dan otomatis meluncurkan instance pengganti dalam 1–3 menit (Desired tetap 2); email notifikasi EventBridge → SNS masuk ke inbox Anda. |

---

## 6. Troubleshooting Lengkap

| Gejala | Penyebab Utama | Solusi |
| --- | --- | --- |
| **Amplify menolak Rewrite URL (`http://` error)** | Amplify `200 (Rewrite)` hanya mengizinkan target `https://`. | Gunakan jembatan **API Gateway HTTP API** (Tahap 9A) atau CloudFront (Opsi Alternatif 2), lalu isi target `https://<api-id>.execute-api.us-west-2.amazonaws.com/<*>`. |
| **Dashboard: `HTTP 404` / `Respons bukan JSON valid`** | Rule `/api/<*>` di Amplify ada di bawah rule SPA, salah tanda `//`, atau API Gateway tidak memakai `/{proxy}` & `ANY /{proxy+}`. | Taruh rule `/api/<*>` di **baris paling atas**; pastikan integration URI API Gateway berakhiran `/{proxy}` (1 garis miring) dan stage `$default` aktif. |
| **Refresh Server Info AZ tidak pernah berubah** | Salah satu target unhealthy, atau hanya ada 1 subnet di ASG/ALB, atau respon ke-cache. | Cek Target Group `lab-tg-web` harus punya **2 target Healthy** (AZ a & b); pastikan pakai `frontend.zip` & `app.py` terbaru (sudah ada `no-store`). |
| **EC2 ASG terus *launch → terminate* berulang** | User data masih menginstal paket saat *Health check grace period* (default 300s) habis. | Naikkan **Health check grace period** ASG menjadi **`1000` detik** dan **jangan** menambahkan `dnf update` di User Data. |
| **Target Group `lab-tg-web` terus `Unhealthy`** | Instance belum selesai boot (< 5 menit), `SG-EC2` salah source, atau NAT Instance gagal meneruskan internet. | Tunggu 5 menit; cek `SG-EC2` inbound port 80 dari `SG-ALB`; cek log boot EC2 di **EC2 → Actions → Monitor and troubleshoot → Get system log**. |
| **`pip install` / `dnf` gagal atau timeout di Private EC2** | NAT Instance belum berfungsi atau kedua subnet private masih memakai 1 route table yang sama. | Pastikan **Source/Destination Check = Stop** di kedua NAT; pastikan `rtb-private-A` (`0.0.0.0/0` → `NAT-Instance-1`) & `rtb-private-B` (`0.0.0.0/0` → `NAT-Instance-2`) terpisah; cek `SG-NAT` terima `10.0.0.0/16` dan NAT punya Public IP. |
| **`rds_connected: false` atau `Unknown database 'labdb'`** | Lupa mengisi `Initial database name = labdb` saat membuat RDS, salah `SG-RDS`, atau password pakai simbol. | Cek `SG-RDS` inbound 3306 dari `SG-EC2`; cek `DB_HOST` & `DB_PASS` (harus huruf & angka saja); pastikan DB `labdb` ada di MySQL. |
| **Error autentikasi `caching_sha2_password`** | Paket `cryptography` belum terpasang di Python backend. | Sudah otomatis diinstal pada `scripts/app-user-data.sh` (`pip3 install ... cryptography`). |
| **`efs_ready: false` (Mounted: Belum Mounted)** | `SG-EFS` belum mengizinkan NFS 2049 dari `SG-EC2`, DNS hostnames VPC mati, atau salah `EFS_ID`. | Cek `SG-EFS` inbound NFS 2049 dari `SG-EC2`; pastikan *Enable DNS hostnames* di VPC aktif; cek mount target EFS ada di Private Subnet A & B. |

**Cara Melihat Log Boot EC2 Tanpa SSH:**
Buka **EC2 → Instances** → pilih instance backend → **Actions → Monitor and troubleshoot → Get system log** (atau buka via **AWS Systems Manager → Session Manager** jika IAM Role SSM terpasang dan lihat `/var/log/user-data.log`).

---

## 7. Clean-Up Resource (Wajib)

Hapus semua resource **secara berurutan** segera setelah selesai praktikum agar tidak ada jam/kredit terpakai (terutama ALB, EC2, dan RDS):

1. **AWS Amplify** — hapus app `lab-frontend-app`.
2. **API Gateway** — hapus HTTP API `lab-api-proxy` *(atau CloudFront distribution jika memakai Alternatif 2)*.
3. **EventBridge & SNS** — hapus EventBridge rule `lab-asg-monitor-rule`, hapus SNS subscription, lalu hapus topic `lab-asg-alerts`.
4. **Auto Scaling Group & Launch Template** — hapus ASG `lab-asg-web` dan **tunggu sampai semua EC2 backend berstatus `Terminated`**, lalu hapus Launch Template `lab-lt-web`.
5. **NAT Instance 1 & 2** — pilih `NAT-Instance-1` & `NAT-Instance-2` → **Instance state → Terminate instance** (tunggu hingga `Terminated`).
6. **ALB & Target Group** — hapus Load Balancer `lab-alb-web`, lalu hapus Target Group `lab-tg-web`.
7. **Amazon RDS** — hapus DB `lab-rds-mysql` (**hilangkan centang** *Create final snapshot* dan *Retain automated backups*, centang konfirmasi acknowledgment), tunggu hingga terhapus, lalu hapus `lab-rds-subnet-group`.
8. **Amazon EFS** — hapus file system `lab-efs-shared`.
9. **VPC & Cek Sisa Billing** — hapus `lab-vpc` (otomatis menghapus subnet, IGW, route table, dan SG). Periksa kembali **EC2 → Elastic IPs** (harus 0), **VPC → NAT Gateways** (harus 0), dan **EC2 → Volumes** (harus 0) agar benar-benar bersih.

> ⚠️ **Penting untuk Akun Free Plan:** Jika kredit habis atau masa 6 bulan terlewati, akun Free Plan dapat ditutup otomatis oleh AWS. Jangan pernah membiarkan resource berjalan setelah kelas/praktikum berakhir.

---

> **Catatan Developer:** Jika Anda mengubah kode [`backend/app.py`](backend/app.py), jalankan `bash scripts/build-user-data.sh` agar [`scripts/app-user-data.sh`](scripts/app-user-data.sh) ikut diperbarui. Jika mengubah [`frontend/index.html`](frontend/index.html), jalankan `bash scripts/package-frontend.sh` untuk memperbarui `frontend.zip`.
