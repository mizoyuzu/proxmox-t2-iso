# preseed の VM ドライラン

この手順は Debian Installer のパーティション配置、既存パーティションの保持、インストール先のファイル、LVM の状態をオフラインで確認するためのものです。**実機・実ディスクでは実行しないでください。** すべての書き込み先は使い捨ての VM ディスクイメージに限定します。

**Current HEAD の fresh VM dry run は未実施です。** 2026-11-21 の結果は過去の HEAD に対する履歴であり、今回修正した partman guard の経路や動作を検証していません。次の VM dry run で guard 修正を再確認し、結果を記録してください。

2026-11-21 に、使い捨て 64 GiB GPT ディスクと UEFI QEMU で final preseed の F テストを実施しました。p1/p2 の保持、p3–p7 の作成、partman の追加ダイアログがないこと、`late_command` による p7 の `pvcreate` / `vgcreate pve`、空き extents 7937 × 4 MiB（31.00 GiB）を確認済みです。最終リマスター ISO の CI ビルド、VM インストーラ完了、およびオフライン検査の結果は、この文書末尾の [CI8 最終検証結果](#ci8-最終検証結果-2026-11-21)に記録しています。

## 1. ホスト要件

Debian/Ubuntu の Linux ホストを使用します。必要な主なツール/パッケージ:

```sh
sudo apt-get update
sudo apt-get install -y qemu-system-x86 qemu-system-gui ovmf parted gdisk xorriso \
  util-linux kmod dosfstools e2fsprogs lvm2
```

- `OVMF_CODE` と `OVMF_VARS` は OVMF の UEFI ファームウェアです。Debian/Ubuntu では `/usr/share/OVMF/OVMF_CODE_4M.fd` と `/usr/share/OVMF/OVMF_VARS_4M.fd` が一般的ですが、実際のファイル名は `find /usr/share/OVMF -maxdepth 1 -type f` で確認してください。
- KVM が利用できない場合、QEMU の例にある `accel=kvm` を `accel=tcg` に、`-cpu host` を `-cpu max` に変更します。TCG は低速です。
- インストール対象 ISO は、このリポジトリの remaster workflow で生成した ISO を指定します。

## partman の対象ディスク guard

Debian trixie の partman-auto 177 では、セレクター実行ファイルは `/lib/partman/automatically_partition/20biggest_free/choices` にあります（[`automatically_partition/_numbers`](https://sources.debian.org/src/partman-auto/177/automatically_partition/_numbers/)、[`20biggest_free/choices`](https://sources.debian.org/src/partman-auto/177/automatically_partition/20biggest_free/choices/)）。`_numbers` の `20 biggest_free` はメニュー優先度と選択肢名の対応表であり、ディレクトリ名は優先度を前置した `20biggest_free` です。preseed の選択肢値には数字接頭辞を除いた `biggest_free` を指定します（partman-base の `debconf_select` が `plugin#[0-9][0-9]` で照合）。セレクターは `$DEVICES` 全体を走査して最大の free extent を返します。`partman-auto/disk=/dev/nvme0n1` は、`partman-auto/method` を設定しない `biggest_free` の選択肢を絞り込みません。

T2 preseed は `partman/early_command` から guard を `/lib/partman/display.d/09t2guard` に配置します。partman-base 237 の [`partman` display hook loop](https://sources.debian.org/src/partman-base/237/partman/) は `/lib/partman/display.d/*` の実行可能ファイルを pathname 順に実行し、partman-auto 177 の display hook は [`display.d/10initial_auto`](https://sources.debian.org/src/partman-auto/177/display.d/10initial_auto/) です。従って `09t2guard` はその hook より前に実行されます。display hook が exit 255 を返すと、partman は `abort 10` で d-i のメインメニューへ戻ります。

Guard は Debian の `20biggest_free/choices` を呼び、選ばれた partman device が GPT の `/dev/nvme0n1` か確認します。さらに installer にロードされた Debian recipe decoder で `pve-final` の最低サイズと、min より大きい factor を持つ有限パーティションの拡張量を計算します。現行レシピでは `/boot` は固定 2048 MB です。残りの PV に 32 MiB（8 extents）と最終パーティションの alignment 用 4 MiB、合計 36 MiB を確保できない場合、guard は exit 255 で自動処理を止めます。エラーは installer log（と /dev/console = シリアルコンソール）に記録され、ディスク構成を直してから再試行できます。

他ディスクや USB インストーラの接続自体は許可します。Debian が `/dev/nvme0n1` 以外を最大 free extent と判断した場合は、書き込みを始める前に停止します。この guard の fixture 検証は block device を使いません:

```sh
./tests/test-partman-t2-guard.sh
```

これは partman hook の wrong-device / 容量不足時の exit 255 と、条件を満たす対象 disk の許可を確認する shell fixture です。fixture は Debian trixie の実ディレクトリ名 `20biggest_free/choices` を再現し、誤った `biggest_free/choices` だけがある場合の拒否も検査します。ただし Debian の実 udeb / ISO の partman ライブラリ自体を展開して guard を実行するテストではありません。QEMU の実際の partman ドライランで guard の許可経路を再検証します。

## 2. 64 GiB のテストディスクを作る

以下の `DISK` は新規の一時ファイルです。実ディスクのデバイス名（例: `/dev/nvme0n1`）を絶対に指定しないでください。

```sh
DISK=/tmp/t2-preseed-dryrun-64g.raw
truncate -s 64G "$DISK"

# 新しい空ファイルだけに対して GPT を作成: p1=200 MiB EFI、p2=8 GiB Linux filesystem
sgdisk --clear \
  --new=1:2048:+200M --typecode=1:ef00 --change-name=1:Existing-EFI \
  --new=2:0:+8G    --typecode=2:8300 --change-name=2:Existing-Linux \
  "$DISK"
sgdisk --print "$DISK"
```

既存の macOS/Ubuntu 領域がある状況を模擬するため、p1 を FAT32、p2 を ext4 にし、保持確認用ファイルを置きます。Linux loop device のパーティションデバイスを使います。

```sh
LOOP=$(sudo losetup --find --show --partscan "$DISK")
echo "$LOOP"  # 例: /dev/loop0。以降、同じシェルで変数を使う
sudo partprobe "$LOOP"
sudo udevadm settle
sudo mkfs.fat -F 32 "${LOOP}p1"
sudo mkfs.ext4 -F "${LOOP}p2"
sudo mkdir -p /mnt/t2-dryrun/p1 /mnt/t2-dryrun/p2
sudo mount "${LOOP}p1" /mnt/t2-dryrun/p1
sudo mount "${LOOP}p2" /mnt/t2-dryrun/p2
echo 'keep p1' | sudo tee /mnt/t2-dryrun/p1/DRYRUN-P1.txt >/dev/null
echo 'keep p2' | sudo tee /mnt/t2-dryrun/p2/DRYRUN-P2.txt >/dev/null
sudo umount /mnt/t2-dryrun/p2 /mnt/t2-dryrun/p1
sudo losetup -d "$LOOP"
```

これはファイルシステムとマーカーファイルを持つ p1/p2 を用意するだけです。macOS の実データや実際の macOS/APFS 起動環境を再現するものではありません。

## 3. OVMF + NVMe で ISO を起動

ISO と OVMF のパスを環境に合わせます。OVMF の可変領域はテンプレートをコピーして使い、共有テンプレートを QEMU から直接書き換えないでください。

```sh
ISO=/path/to/debian-13-t2-proxmox.iso
DISK=/tmp/t2-preseed-dryrun-64g.raw
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS_TEMPLATE=/usr/share/OVMF/OVMF_VARS_4M.fd
OVMF_VARS=/tmp/OVMF_VARS-t2-dryrun.fd
cp "$OVMF_VARS_TEMPLATE" "$OVMF_VARS"

qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 8G -smp 4 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$OVMF_VARS" \
  -drive if=none,id=installcd,file="$ISO",media=cdrom,readonly=on \
  -device ide-cd,drive=installcd \
  -drive if=none,id=t2disk,file="$DISK",format=raw \
  -device nvme,drive=t2disk,serial=T2DRYRUN0001 \
  -boot order=d,menu=on \
  -display gtk -serial mon:stdio
```

`-display gtk` は UEFI/GRUB とインストーラ画面用、`-serial mon:stdio` は QEMU のシリアル接続/モニタ用です。この ISO の通常の GRUB エントリに serial kernel console 引数が含まれるとは限らないため、インストーラ画面は GTK 側で操作してください。QEMU モニタに切り替えるにはシリアル端末で `Ctrl-A` の後 `C` を押します。

起動後、GRUB の通常 **Install** がデフォルトであることを確認します。自動インストールを試す場合は、GRUB の `t` ホットキーを明示的に押して `Automated install (T2 Proxmox)` を選択します。通常 Install を選んだままタイムアウトさせると、自動インストールにはなりません。

T2 用 preseed はモードごとに分離されています。自動用は `/install.amd/preseed-auto.cpio`（`preseed.cfg` のみ）を `/install.amd/initrd.gz` に連結した `/install.amd/initrd-t2auto`、手動用は `/install.amd/preseed-manual.cpio`（`preseed-manual.cfg` のみ）を連結した `/install.amd/initrd-t2manual` です。Debian の initrd-preseed は initrd 直下の `/preseed.cfg` を kernel command line と無関係に読み込むため、単一 initrd を共有すると自動用の partman 設定が手動モードへ漏れます。GRUB の T2 自動インストール項目と BIOS/isolinux の `t2auto` は `initrd-t2auto`、手動項目と `t2manual` は `initrd-t2manual` を使います。stock の Install / Graphical install / Advanced options は main または gtk initrd を使うため preseed を受け取りません。Debian 標準の **Advanced > Automated install** は T2 用の自動インストール項目ではありません。

シリアルコンソールで自動インストールを試す場合は、GRUB メニューで `c` を押してコマンドラインを開き、次のように起動します。

```text
linux /install.amd/vmlinuz auto=true priority=critical preseed/file=/preseed.cfg console=ttyS0,115200n8 --- quiet
initrd /install.amd/initrd-t2auto
boot
```

シリアルコンソールでは Debian Installer が言語候補を display level 0 に絞るため、通常の候補は C/英語だけです。preseed は `localechooser/languagelist=ja` を質問に直接設定するので、`debian-installer/language=ja` だけでは不足するシリアルを含め、どのコンソールでも言語質問をスキップします。CI8 の最終ビルドと VM ドライラン結果は、この文書末尾の [CI8 最終検証結果](#ci8-最終検証結果-2026-11-21)を参照してください。

インストーラでは root パスワードを対話入力します。パスワードは記録・共有せず、preseed に追加しません。インストール後は root password SSH を許可します。これは個人用セットアップで受け入れるリスクであり、信頼できるローカル LAN からのみ接続し、SSH をインターネットへ公開したり router の port forwarding を設定したりしないでください。任意の root 公開鍵も追加できますが、現在の設定では password authentication も有効なままです。自動エントリでインストールを完了した後は、インストール済み OS を初回起動する前に VM を poweroff してください。QEMU モニタで `system_powerdown` を実行するか、インストーラの電源オフ操作を使います。first-boot のネットワーク処理を走らせず、インストール直後の状態をオフラインで確認します。

## 4. オフライン検証

QEMU を終了してテストディスクが使用されていないことを確認してから、loop device に再接続します。以下の管理者権限が必要な操作には `sudo` を付けています。

```sh
DISK=/tmp/t2-preseed-dryrun-64g.raw
LOOP=$(sudo losetup --find --show --partscan "$DISK")
sudo partprobe "$LOOP"
sudo udevadm settle

# MiB 表示で全パーティションと free space を確認
sudo parted -s "$LOOP" unit MiB print free
sudo sgdisk -i 1 "$LOOP"
sudo sgdisk -i 2 "$LOOP"
sudo sgdisk -i 7 "$LOOP"
```

### 実測値（現行レシピ、2026-12-01）

Debian `partman-auto/expert_recipe` のサイズ指定は decimal MB（1 MB = 10^6 bytes）です。以下の MiB/GiB は `parted` 等で確認した binary 単位の表示で、レシピ値とは数値が一致しません。

| 番号 | 用途 | レシピ値 / 初期値 | VM での実測 |
| --- | --- | --- | --- |
| p1 | 既存 ESP | 200 MiB | 200 MiB、保持。PARTUUID は前後で不変 |
| p2 | 既存 Linux filesystem | 8192 MiB | 8192 MiB、保持。PARTUUID は前後で不変 |
| p3 | 新規 ESP | 512 MB | 488.0 MiB。p1 を再利用しない |
| p4 | `/boot` | 2048 MB | 1.9 GiB |
| p5 | swap | 4096 MB | 3.8 GiB |
| p6 | root ext4 | 20480 MB | 19.1 GiB |
| p7 | LVM 予約領域 | 残り全部 | 30.5 GiB、`LVM2_member` |

p7 は Linux LVM type GUID `E6D6D379-F507-44C2-A23C-238F2A3DF928` で、VG `pve` は 1 PV / 0 LV、`VFree` 30.53 GiB でした。空き extents は 7815 × 4 MiB です。p1/p2 の保持は PARTUUID が前後で不変であることでも確認しました。2026-11-21 の旧レシピ（`/boot` 1536 MB）では p7 が 31.0 GiB / 7937 extents でした。

### p1/p2 の保持

既存領域が上書きされていないことを、パーティション情報と作成したマーカーの両方で確認します。

```sh
sudo mkdir -p /mnt/t2-dryrun/p1 /mnt/t2-dryrun/p2
sudo mount -o ro "${LOOP}p1" /mnt/t2-dryrun/p1
sudo mount -o ro,noload "${LOOP}p2" /mnt/t2-dryrun/p2
sudo cat /mnt/t2-dryrun/p1/DRYRUN-P1.txt
sudo cat /mnt/t2-dryrun/p2/DRYRUN-P2.txt
sudo umount /mnt/t2-dryrun/p2 /mnt/t2-dryrun/p1
```

両方のマーカーが読め、`parted`/`sgdisk` で p1/p2 のサイズ・種類が変わっていないことを確認します。

### VG と空き extents

初回起動前の状態で p7 の PV/VG が `pve` として存在し、thin pool 用の空き extents が残ることを確認します。ホストに同名 `pve` VG がある場合は名前衝突の危険があるため、この操作を行わず、同名 VG のない使い捨て Linux 検証環境を使ってください。

```sh
PART7="${LOOP}p7"
sudo pvscan --cache --devices "$PART7"
sudo vgchange --devices "$PART7" -ay pve
sudo pvs --devices "$PART7" -o pv_name,vg_name,pv_size,pv_free
sudo vgs --devices "$PART7" -o vg_name,vg_size,vg_free,vg_free_count pve
sudo lvs --devices "$PART7" -a -o vg_name,lv_name,lv_attr,lv_size pve
```

`pve` VG と正しい p7 PV が表示され、VG に空き extents が残っていることが期待値です。first-boot をまだ実行していないため、`pve/data` thin pool はこの時点では作成されていない想定です。

### インストール先のファイル

この設計では root は通常パーティション p6、`/boot` は p4 です。読み取り専用で mount して T2 カーネルと first-boot/SSH のファイルを確認します。

```sh
ROOT=/mnt/t2-dryrun/root
sudo mkdir -p "$ROOT"
sudo mount -o ro,noload "${LOOP}p6" "$ROOT"
sudo mount -o ro "${LOOP}p4" "$ROOT/boot"

# vmlinuz と対応する initrd が /boot に存在すること
sudo find "$ROOT/boot" -maxdepth 1 -type f \
  \( -name 'vmlinuz-*-pve-t2' -o -name 'initrd.img-*-pve-t2' \) -print

sudo test -f "$ROOT/etc/systemd/system/first-boot-proxmox.service"
sudo test -f "$ROOT/etc/ssh/sshd_config.d/10-t2.conf"
sudo test -f "$ROOT/usr/local/sbin/first-boot-proxmox.sh"
sudo grep -E '^(PermitRootLogin|PasswordAuthentication)[[:space:]]+yes$' \
  "$ROOT/etc/ssh/sshd_config.d/10-t2.conf"

sudo umount "$ROOT/boot" "$ROOT"
sudo vgchange --devices "$PART7" -an pve
sudo losetup -d "$LOOP"
```

`find` の結果に `vmlinuz-*-pve-t2` と `initrd.img-*-pve-t2` の両方があり、`test` がすべて成功することを確認します。旧 `*-t2-pve` 命名は過去の CI8/CI10 記録用です。確認に失敗した場合は記録を残して調査し、実機には進まないでください。

## 5. 片付け

loop device が切り離され、QEMU が停止していることを確認します。テストディスクと OVMF vars は使い捨ての `/tmp` ファイルです。実ディスクやホストの LVM を操作・削除しないでください。

## CI8 最終検証結果 (2026-11-21)

以下は最終 CI ISO を使った使い捨て VM ドライランの記録です。証跡ファイルはユーザー指定の `proxmox-t2-iso-vmtest` evidence bundle にあります。検証対象は ISO の preflight、Debian Installer の完了、インストール済みディスクのオフライン状態までです。

### CI artifact と ISO preflight — PASS

- GitHub Actions run **44922625539**、build commit **16798c5**。ISO SHA-256 は `f8655a1a7a1372bca972038fc1872eb3240f86105a98bea64b498aa1ec4bde2e`。artifact ZIP と抽出 ISO の両方でチェックサム PASS。
- Preflight PASS: ISO root と main initrd に `/preseed.cfg` はなく、main initrd の `/dev/console` と `/dev/null` は character device。`preseed-initrd.cpio` は `preseed.cfg` のみで、日本語用 `localechooser/languagelist` / `debian-installer/language` 行を含み、root/user password は preseed していません。
- `initrd-t2auto` は `preseed-initrd.cpio` に main initrd を連結したもの。combined initrd を使うのは T2 自動インストール項目だけで、stock Install / Graphical install / Advanced options は preseed-free であることを確認。

### VM installer — PASS

- 新規の使い捨て **64 GiB NVMe** ディスクを UEFI/OVMF と serial console を使う QEMU VM に接続。GRUB CLI で `auto=true priority=critical preseed/file=/preseed.cfg console=ttyS0,115200n8 --- quiet` と `initrd /install.amd/initrd-t2auto` を指定して起動しました（完全な QEMU invocation は `run-qemu-ci8.sh`）。
- 言語、location、locale、keyboard、timezone、anna の質問は表示されず、対話入力は root password とその確認入力のみでした。インストーラは完了して reboot を要求。
- QEMU の `-no-reboot` により要求時に VM が停止したため、インストール済み OS は起動していません。first boot も行っていません。
- 操作上の異常: 最初の GRUB キー入力は中断。後の余分な tab/input で一時的にインストーラのメインメニューへ戻りましたが、インストーラを再開して完了しました。これは操作上の中断で、コード障害は観測されませんでした。

### インストール済みディスクの読み取り専用オフライン検査 — PASS

- p1/p2 の `DRYRUN-P1` / `DRYRUN-P2` marker と PARTUUID（それぞれ `D3BF572A-F2E3-4C98-8314-BF267884ABF5` / `80C42A46-7629-4401-87B3-D1A398A09C33`）を保持。
- Partition layout: p3 vfat、p4 ext4、p5 swap、p6 ext4、p7 LVM2_member。VG `pve`: 1 PV、0 LV、VFree **33,290,190,848 bytes**（first-boot 前の状態）。
- `6.18.56-t2-pve` kernel と initrd が存在し、`first-boot-proxmox.service` は enable 済み。SSH 設定は `PermitRootLogin yes` / `PasswordAuthentication yes`。locale `ja_JP.UTF-8`、keyboard `jp`、timezone `Asia/Tokyo`、hostname `pve-mbp` を確認し、`/tmp/t2-debs` は存在しません。
- インストール済み `/etc/default/grub` は `GRUB_DEFAULT=0` で、生成済み `grub.cfg` の先頭 entry は T2 kernel を指定。**first-boot script 内の GRUB pin は実行も検証もしていません**（installed OS を起動していないため）。

### 未検証事項とリスク

実機 T2 hardware は未検証です。公開 ISO に Apple firmware は含みません。インストール済み OS の boot、first-boot PVE provisioning、live SSH、`vmbr0`、first-boot による GRUB pin、および first boot は未検証です。Proxmox Web UI の動作も確認していません。Debian の current point release が変わった場合は ISO を再検証してください。

証跡一覧: `CI8-FINAL-REPORT.txt`、`CI8-PREFLIGHT.txt`、`CI8-CHECKSUMS.txt`、`CI8-SERIAL-CLEAN.txt`、`ci8-offline-checks.txt`、`ci8-late-command-evidence.txt`、`ci8-installed-grub-defaults.txt`、`ci8-installed-grub.cfg`、`ci8-installed-first-boot.sh`、`run-qemu-ci8.sh`。

<a id="ci10-grub-pin"></a>

## CI10 first-boot GRUB pin failure と修正 (2026-11-22)

r3 kernel/script の VM 検証では first-boot provisioning（`pve-cluster`、thin pool、SSH、PVE 管理 endpoint を含む）は完了しましたが、**GRUB pin は FAIL** でした。`/etc/default/grub` は `Advanced options for Debian GNU/Linux>Debian GNU/Linux, with Linux 6.18.56-t2-pve` を選択していた一方、PVE 導入後に生成されたメニュー名は `Advanced options for Proxmox VE GNU/Linux>Proxmox VE GNU/Linux, with Linux 6.18.56-t2-pve` でした。そのため Boot 2 では T2 kernel ではなく、先頭の PVE kernel `7.0.14-30-pve` が選択されました。

原因は、インストール済み PVE の grub integration に合わせてメニューを再生成する前に、古い Debian メニューからタイトルを読み取っていたことです。以前の検証は `set default` が要求した文字列と一致することしか確認せず、現在のメニューに同じタイトルの non-recovery T2 entry があるかを確認していませんでした。最初の修正では表示タイトルを pin 先にしましたが、表示名は package operation 後に変わり得ます。

現在の `scripts/first-boot-proxmox.sh` は `/boot/grub/grub.cfg` の linux line から実際の `vmlinuz-<version>` を読み、`$menuentry_id_option` を使った `gnulinux-advanced-<bootid>>gnulinux-<version>-advanced-<bootid>` の組み合わせだけを受け入れます。generic `gnulinux-simple-*` ID は使いません。複数の T2 kernel があれば現在動作中の T2 version を優先し、そうでなければ GRUB の最初の version-specific T2 entry を選びます。GRUB default はネットワーク/APT より前に更新し、全 package operation 後に再生成・再検証します。古い `Parent>Title` default はこの手順で ID path に移行します。stock PVE kernel entry は GRUB 内に残るため、手動選択できます。

shell 回帰テストは古い Debian title default と PVE title の異なる menu を fixture にし、ID path への移行、複数 T2 version の選択、および title 変更後も同じ ID が解決することを確認します。合成 OVMF 検査では実際の GRUB 2.12 が Debian と Proxmox の異なる menu title で version-specific T2 ID を選ぶことを確認しました。続く QEMU/OVMF boot smoke では実 kernel binary を使い、Debian と PVE の menu title のどちらでも同じ ID path が `6.18.56-t2-pve` を起動し、`GRUB_DEFAULT=0` の control が `7.0.14-30-pve` を起動することを確認しました。これは GRUB の ID 解決と kernel 選択を検証する狭い boot test であり、full installer や更新後の first-boot service 全体の再検証ではありません。CI8 の full installer VM は引き続き installed OS を起動していません。今回の検査に実機または実ディスクは使用していません。同じ CI10 証跡には `pve-firewall: iptables-restore: unable to initialize table 'raw'` も記録されていますが、これは別の kernel 設定課題であり、今回変更していません。

証跡 bundle: `r4-firstboot-evidence/CI10-FIRSTBOOT-REPORT.txt`、`offline-boot1-grub-menu.txt`、`grub-after-boot1.cfg` / `grub-boot1-final.cfg`。

## vmbr0 と管理 readiness の確認

first-boot は Proxmox/`ifupdown2` の導入後に `/etc/network/interfaces` へ `vmbr0` を書き、live network reload は行いません。`/var/lib/first-boot-proxmox.done` は設定 stage 完了を示します。`/var/lib/first-boot-proxmox.status` が `awaiting-reboot <boot-id>` の間は、まだ bridge と管理 service の readiness を確認していません。

VM では first-boot が終わった状態で一度停止し、インストール済み OS を次に起動して次を確認します。

```sh
cat /var/lib/first-boot-proxmox.status
grep -nE '^(auto vmbr0|iface vmbr0|    bridge-ports)' /etc/network/interfaces
ifquery vmbr0
ifquery --list | grep -Fx vmbr0
```

設定確認後に guest を reboot します。次の boot で `pve-management-ready.service` が管理機能を確認します。

```sh
systemctl status pve-management-ready.service
cat /var/lib/first-boot-proxmox.status
ip -4 -o addr show dev vmbr0 scope global
ip -4 route get 1.1.1.1
getent ahostsv4 pve-mbp
systemctl is-active ssh pve-cluster pvedaemon pveproxy pvestatd
pvesm status
curl -kfsS -o /dev/null https://127.0.0.1:8006/
```

期待する status は `ready <この boot の ID> <vmbr0 IPv4>` です。ready unit は active な `local-lvm` と HTTPS endpoint も確認し、後続 boot では以前の status を再利用しません。失敗すると `not-ready <current-boot-id>` を記録して30秒後に再確認します。service log は `journalctl -u pve-management-ready.service`、hosts 同期は `journalctl -u pve-cluster.service` で調べます。`pve-cluster` 起動前の lease 同期待ちは最大30秒で、timeout しても以前の hosts mapping を保持して cluster start を続けます。

HTTPS の検査は local endpoint の到達性を確認します。`curl -k` は現在の IP と TLS certificate SAN の一致を確かめません。`pvecm updatecerts --force` は既定 node cert を強制再生成するため自動実行しません。独自 certificate を残したまま IP identity を更新する必要がある場合は、PVE certificate 設定を別途確認してください。ホスト名変更後は `sync-pve-mbp-hosts.sh` が旧 `pve-mbp` mapping を変更しません。実行中の boot 中に DHCP lease が更新された場合は、次回 `pve-cluster` 起動時または reboot 時に hosts を同期します。

このネットワーク更新を guest で検証するときは、`tests/test-pve-management-network.sh` の host-side test だけで完了扱いにせず、VM の first-boot/reboot を行い、上記の status と bridge/endpoint を記録してください。

## 案B: PVE T2 kernel の自動インストール / 手動パーティション検証

以下は `*-pve-t2` kernel と自動・手動の2つの T2 インストール項目を持つ ISO 用です。上記の CI8/CI10 記録は旧 `*-t2-pve` kernel の履歴として残してあります。実機・実ディスクでは実行せず、必ず使い捨て VM ディスクを使ってください。

### 自動インストール harness

必要なツールは QEMU x86_64、OVMF、`sgdisk`、`losetup`、`partprobe`、`mkfs.fat`、`mkfs.ext4`、`sudo`、SSH client、`curl` です。harness は新しい `/tmp/pve-t2-auto.*` 内の raw image だけを対象にし、block device を指定する引数はありません。既定では KVM を使います。KVM が使えない場合は `--accel tcg` を指定してください。

```sh
ISO=/path/to/debian-13-t2-proxmox.iso
WORKDIR=/tmp/pve-t2-auto-plan-b

# Boot 0: 64 GiB GPT image を作成。p1=既存 ESP 200 MiB、p2=既存 Linux 8 GiB。
# 両方に DRYRUN marker を作成し、残りを自動インストールの空き領域にする。
tests/vm/pve-t2-auto.sh install --iso "$ISO" --workdir "$WORKDIR" --accel kvm
```

GRUB では通常の stock `Install` を既定のままにし、自動項目の hotkey `t` を明示的に押します。root password は installer に対話入力し、記録しないでください。インストール完了後は、インストーラが再起動を要求した時点で VM を power off し、ISO から再度起動しない状態にします。続いて以下を実行します。

```sh
# Boot 1: first-boot-proxmox の完了と awaiting-reboot status を SSH 経由で確認。
tests/vm/pve-t2-auto.sh boot1 --workdir "$WORKDIR" --accel kvm

# Boot 1 の QEMU を graceful stop してから Boot 2 を開始する。
tests/vm/pve-t2-auto.sh stop --workdir "$WORKDIR"

# Boot 1 の guest 停止後の Boot 2: kernel / T2BCE / ZFS / PVE services /
# vmbr0 / SSH / Web UI / pvesm を確認。
tests/vm/pve-t2-auto.sh boot2 --workdir "$WORKDIR" --accel kvm

# QEMU monitor 経由で ACPI powerdown を送る。
tests/vm/pve-t2-auto.sh stop --workdir "$WORKDIR"
```

`boot1` と `boot2` は GTK の QEMU window を起動し、host の `127.0.0.1:22222` と `:28006` に SSH/Web UI を forward します。別用途でポートが使われている場合は `--ssh-port` / `--web-port` を変更してください。SSH password は端末の prompt にのみ入力し、スクリプト・環境変数・ログへ保存しません。Boot 1 は `TimeoutStartSec=3600` と揃えた最大 60 分待ち、oneshot service が `active` となり completion marker が存在することを両方確認します。Boot 2 のスクリプトは guest 内で `uname -r`、`lsmod` (常に `t2bce_core`、Apple PCI device がある場合のみ `t2bce_vhci`)、`modinfo zfs`、`ssh` / PVE services、`vmbr0` の global IPv4、HTTPS/8006、`pvesm status` の `local-lvm` active を検査します。加えて host 側から forward された Web UI に接続します。T2 BCE device の無い VM では `t2bce_vhci` の module init が `-EPROBE_DEFER` (517) で失敗するため、harness は VM では `modinfo t2bce_vhci` による module の存在確認のみを行います。同じ理由で `pve-management-ready.service` は VM 上では ready にならず retry を続けるので、VM dry run の合否判定には使いません (実機で確認する項目です)。

自動項目の完了後、作成済み raw image を読み取り専用で調べ、p1/p2 の marker が残り、既存 PARTUUID が変化していないことも記録してください。harness が失敗した場合は VM の GTK console、first-boot log、`pve-management-ready.service` の journal を確認します。T2 hardware がない VM では一部の Apple 固有モジュールのロード可否が実機と異なる場合があり、その差分を記録して、VM の成功を実機動作の証明とは扱わないでください。

### 手動パーティションモード (partman UI は人手で1回)

手動 UI は自動化せず、使い捨ての 64 GiB GPT image を使って人手で1回確認します。自動モード用 image と混ぜず、別の workdir を使います。既存 §2 の `truncate` / `sgdisk` / marker 手順で `DISK="$WORKDIR/disk.raw"` を作り、p1=200 MiB FAT32 ESP、p2=8 GiB ext4 Linux を既存領域として作って両方に marker を置きます。次の起動例で `WORKDIR` は `/tmp/pve-t2-auto.*` 以下にしてください。これは QEMU harness の post-install boot1/boot2 検査を手動インストール後にも再利用するための名前です。

```sh
ISO=/path/to/debian-13-t2-proxmox.iso
WORKDIR=/tmp/pve-t2-auto-manual
DISK="$WORKDIR/disk.raw"
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
OVMF_VARS_TEMPLATE=/usr/share/OVMF/OVMF_VARS_4M.fd
OVMF_VARS="$WORKDIR/OVMF_VARS.fd"
mkdir -p "$WORKDIR"
cp -- "$OVMF_VARS_TEMPLATE" "$OVMF_VARS"

# §2 の作成コマンドを DISK に対して実行し、64 GiB GPT + p1/p2 marker を用意。
# その後、手動 UI 用に QEMU を起動:
qemu-system-x86_64 \
  -machine q35,accel=kvm -cpu host -m 8G -smp 4 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file="$OVMF_VARS" \
  -drive if=none,id=installcd,file="$ISO",media=cdrom,readonly=on \
  -device ide-cd,drive=installcd \
  -drive if=none,id=t2disk,file="$DISK",format=raw \
  -device nvme,drive=t2disk,serial=T2MANUAL0001 \
  -netdev user,id=net0 -device e1000,netdev=net0 \
  -boot order=d,menu=on -display gtk -serial mon:stdio
```

1. GRUB の stock `Install` が既定であることを確認し、手動 T2 entry の hotkey `m` を押す。locale/network は preseed、root password は対話入力する。
2. Debian Installer の Partition disks で **Manual** を選び、p1/p2 を変更せず、64 GiB disk の空き領域に次の構成を作る。既存 macOS/APFS/Ubuntu 領域を消す操作はしない。

   | 用途 | サイズ | 種類 / mountpoint |
   | --- | ---: | --- |
   | 既存 p1 | 200 MiB | FAT32 ESP。変更しない |
   | 既存 p2 | 8 GiB | ext4。変更しない |
   | 新 ESP | 512 MiB | EFI System Partition、`/boot/efi` |
   | `/boot` | 2 GiB | ext4、`/boot` |
   | swap | 4 GiB | swap area |
   | `/` | 24–32 GiB | ext4、`/` |
   | LVM PV | 残り | physical volume for LVM。VG `pve`、初期 LV は作らない |

3. LVM configuration で VG `pve` を作成する。partman の summary で p1/p2 が保持され、新規 ESP/boot/swap/root/PV だけが空き領域内にあることを確認してから変更を書き込む。
4. installer の late_command が `t2-target-setup.sh manual` を実行する。これは手動 UI で作成・mount 済みの `/target` に対する検証なので、installer を完了させて一度だけ実行する。終了後は VM の `/target/var/log/t2-target-setup.log` に manual mode と成功結果が記録されていることを確認する。スクリプトを host 上で直接実行したり、実ディスクを `/target` に mount したりしない。別途 unit test を実行する場合は `tests/test-target-setup.sh` を使い、QEMU で作った disposable target 以外を渡さない。
5. インストール終了後、reboot 前に VM を power off する。手動 target に対する Boot 1 / Boot 2 は auto harness の検査モードを再利用できる。

   ```sh
   tests/vm/pve-t2-auto.sh boot1 --workdir "$WORKDIR" --accel kvm
   tests/vm/pve-t2-auto.sh stop --workdir "$WORKDIR"
   tests/vm/pve-t2-auto.sh boot2 --workdir "$WORKDIR" --accel kvm
   tests/vm/pve-t2-auto.sh stop --workdir "$WORKDIR"
   ```

   Boot 1 で first-boot 完了を確認し、graceful shutdown 後の Boot 2 で kernel / service / network / Web UI / `pvesm` を確認する。最後に p1/p2 の marker と PARTUUID が前後で同じことを確認する。

## ISO remaster の再現性チェック (独立手順)

`scripts/pack-reproducible-cpio.sh` は archive member を `LC_ALL=C` で整列し、uid/gid を `0:0`、mtime を `SOURCE_DATE_EPOCH`（未指定時は `946684800`）に正規化してから `newc` を作ります。メイン initrd と preseed cpio はこの同じ packer / cpio flags を使います。`--reproducible` により inode / filesystem ID も安定化し、ファイル mode・symlink・special-file type は変更しません。

小さな独立 fixture を2つの別ディレクトリから梱包して SHA-256 と展開後の mode / symlink / content を確認するコマンド:

```sh
umask 0022
SOURCE_DATE_EPOCH=946684800 scripts/check-cpio-reproducible.sh
```

Debian ISO と同じ kernel deb 入力で **ISO 全体**も比較するときは、各ビルドを別の空の working directory で実行します（remaster はそのディレクトリに `iso-work/` を作ります）。`REPO`, `DEBIAN_ISO`, `KERNEL_DEB_DIR` は実際の絶対パスに置き換えてください。

```sh
umask 0022
export SOURCE_DATE_EPOCH=946684800
REPO=/path/to/proxmox-t2-iso
DEBIAN_ISO=/path/to/debian-13.iso
KERNEL_DEB_DIR=/path/to/kernel-debs
mkdir -p /tmp/remaster-repro-a /tmp/remaster-repro-b
(cd /tmp/remaster-repro-a && DEBIAN_ISO="$DEBIAN_ISO" KERNEL_DEB_DIR="$KERNEL_DEB_DIR" "$REPO/scripts/remaster-iso.sh" /tmp/remaster-repro-a/remastered.iso)
(cd /tmp/remaster-repro-b && DEBIAN_ISO="$DEBIAN_ISO" KERNEL_DEB_DIR="$KERNEL_DEB_DIR" "$REPO/scripts/remaster-iso.sh" /tmp/remaster-repro-b/remastered.iso)
sha256sum /tmp/remaster-repro-a/remastered.iso /tmp/remaster-repro-b/remastered.iso
cmp -s /tmp/remaster-repro-a/remastered.iso /tmp/remaster-repro-b/remastered.iso && echo 'PASS: ISO bytes match'
```

The fixture check verifies deterministic cpio bytes without downloading inputs or building an ISO. ISO-level reproducibility must be established by the two-build comparison above; a matching cpio result alone does not prove that xorriso emits byte-identical complete ISO files.

**保存するスクリーンショット**: (a) GRUB menu (stock default と auto/manual の識別が読める状態)、(b) partman の全 partition summary (p1/p2 と新規領域が同時に見える状態)、(c) 新 ESP、`/boot`、root、swap、LVM PV の詳細/mountpoint 画面、(d) 「Write the changes to disks?」確認画面と直前の layout、(e) late_command 後の installer completion。root password、SSH password、秘密情報が画面や端末に写らないようにし、パスワード入力画面は撮影しない。スクリーンショットとログには ISO SHA-256、commit、VM disk layout、実施日を添えて evidence として保管する。
