#!/bin/bash
# Membuat frontend.zip (index.html harus berada di root zip) untuk upload ke AWS Amplify.
set -euo pipefail
cd "$(dirname "$0")/../frontend"
rm -f ../frontend.zip
zip ../frontend.zip index.html
echo "OK -> frontend.zip"
