# GitHub Actions セルフホストランナー（KVM 仮想マシン・job ごとに使い捨て）

任意のリポジトリ・Organization で使えるセルフホストランナーです。**job ごとに新しい仮想マシンを起動し、job が終わったら VM もディスクも削除します。** ランナーと Docker、そして実行される job はすべてその VM の中で動きます。

ワークフローでは `self-hosted` を書かず、ラベル 1 つで選べます:

| `runs-on:` | VM |
| --- | --- |
| `ubuntu-x64` | Ubuntu 26.04 LTS（x86-64） |
| `ubuntu-arm64` | Ubuntu 26.04 LTS（arm64） |

ホストと同じアーキテクチャは KVM で動きます。違うほう（x86-64 ホストなら arm64）は QEMU のエミュレーション（TCG）で動くため、何倍も遅くなります。

```
ホスト（Linux + Docker + /dev/kvm）
└─ Compose プロジェクト REPO-runner（1 つだけ。このディレクトリの docker compose ps / logs / stop / down で全部見える）
   ├─ firewall-image + builder-x64 / builder-arm64（アーキテクチャごとの準備済みイメージを作り、更新する。ボリューム REPO-runner_golden に書けるのはここだけ）
   └─ スロットごと（vm-x64-1, vm-x64-2 …, vm-arm64-1 …）
      ├─ firewall-<arch>-<n>（nftables でネットワークを隔離。インターネットだけ許可）
      └─ vm-<arch>-<n>（QEMU だけ。非 root（uid 10001）・cap_drop ALL・/dev/kvm のみ・QEMU の seccomp。firewall とネットワークを共有）
      ├─ /golden（読み取り専用）  準備済みイメージ（Ubuntu 26.04・rootless Docker・runner 入り、登録情報なし）
      └─ job ごと: VM 起動（golden の上に暗号化した使い捨てディスク）→ job 1 つ → 電源断 → ディスクと鍵を削除
         ├─ actions/runner（JIT ランナー: 1 job だけ受けて GitHub から自動で消える）
         └─ rootless Docker（runner ユーザーの権限で動く。job は VM の中でも root になれない）
```

## 必要なもの

- x86_64 または arm64 の Linux ホスト（もう一方のアーキテクチャはエミュレーションで動きます）
- 仮想化支援（Intel VT-x / AMD-V）が有効で `/dev/kvm` があること。ホスト自身が VM の場合は入れ子の仮想化（nested virtualization）を有効にしてください
- Docker Engine と docker compose プラグイン（rootful。rootless Docker では `/dev/kvm` を開けないことがあります）
- 同時 job 1 つあたりの目安: CPU 2・メモリ 4 GB・ディスク 64 GB（`.env` で変更）。エミュレーションの VM も同じ量を使い、CPU はより多く消費します

確認:

```bash
ls -l /dev/kvm          # crw-rw---- ... /dev/kvm があれば OK
```

## 使い方

```bash
cp .env.example .env
nano .env               # RUNNER_URL を設定
bash setup.sh           # 起動（x64 と arm64 を 1 台ずつ。初回は VM イメージの準備に時間がかかります）
```

`.env` の最低限:

```
RUNNER_URL=https://github.com/OWNER/REPO     # Organization なら https://github.com/ORG
```

ワークフロー側（`.github/workflows/ci.yml` など）:

```yaml
jobs:
  build:
    runs-on: ubuntu-x64
  build-arm:
    runs-on: ubuntu-arm64
    timeout-minutes: 1440   # エミュレーションで遅いので、GitHub 側の上限（既定 360 分）も延ばす
```

- ランナーに付けるラベルは `ubuntu-x64` か `ubuntu-arm64` の 1 つだけです（以前の `RUNNER_LABELS` は廃止。`setup.sh` が `.env` から消します）
- 同じラベルの GitHub ホストランナーはないので、`self-hosted` を書かなくてもこのランナーに割り当てられます
- job の `timeout-minutes`（既定 360 分）は GitHub 側の制限です。エミュレーションの job が長くかかる場合はワークフローで延ばしてください

### トークン

job ごとに使い捨てのランナーを GitHub に発行するため、ランナーを管理できるトークンを `.env` の `GITHUB_TOKEN` に保存します（`chmod 600`）。`setup.sh` が次の順で探して自動で書き込みます:

| 方法 | |
| --- | --- |
| `.env` の `GITHUB_TOKEN=` に書く | |
| `GITHUB_PAT=... bash setup.sh` | fine-grained トークン。リポジトリなら Administration: Read and write、Organization なら Self-hosted runners: Read and write |
| `gh auth login` しておく | `gh auth token` の値を使います |

トークンを持つのは QEMU のコンテナだけで、VM（job）には渡りません。送信先は `https://api.github.com` に固定しています（設定では変えられず、HTTPS 以外とリダイレクトも拒否）。VM に渡るのは、その VM 専用で 1 回しか使えないランナー設定（JIT 設定）だけです。これもメモリ上（tmpfs）にだけ置き、ディスクには書きません。

### 台数（同時に動く job 数）

```bash
bash setup.sh --x64 3 --arm64 1    # x64 を 3 スロット、arm64 を 1 スロット
bash setup.sh --arm64 0            # arm64 を使わない
```

- 指定しなければ、今あるスロット数を保ちます（各アーキテクチャ最低 1）。`--count N` は `--x64 N` と同じです
- スロットごとに別の VM・Docker・ディスクなので、同時に動く job 同士でポート・イメージ・ボリュームは衝突しません
- 全スロットは 1 つの Compose プロジェクト（`REPO-runner`）のサービスです。`setup.sh` が `docker-compose.override.yml` にスロットを書き出し、`docker-compose.yml` のひな形（profile `template`。単独では起動しません）を `extends` で使います。docker compose 2.24 以降が必要です
- 減らすときも `setup.sh` で数を指定するだけです。要らなくなったスロットは止めて、そのボリューム（job のディスクだけ）も消します

### 名前

コンテナ・ボリューム（ディスク）・VM・ランナーの名前は `RUNNER_URL` のリポジトリ名（Organization の URL なら Organization 名）から付けます。小文字にし、英数字・`-`・`_` 以外は `-` に置き換えます（最大 32 文字）。

| 対象 | `RUNNER_URL=https://github.com/OWNER/My.App` の場合 |
| --- | --- |
| Compose プロジェクト | `my-app-runner`（1 つだけ。`setup.sh` が `.env` の `COMPOSE_PROJECT_NAME` に書きます） |
| サービス | `vm-x64-1`、`vm-x64-2` …、`vm-arm64-1` …（それぞれ `firewall-<arch>-<n>` と組）、`builder-x64` / `builder-arm64` と `firewall-image` |
| ボリューム（ディスク） | `my-app-runner_vm-x64-1` …（スロットごと。job のディスクだけ）、`my-app-runner_golden`（準備済みイメージ。全スロットで共有、`.env` の `GOLDEN_VOLUME`） |
| コンテナ | `my-app-runner-vm-x64-1` / `my-app-runner-firewall-x64-1`、`my-app-runner-builder-x64` … |
| ネットワーク | `my-app-runner_runner`（Runner 専用） |
| ランナー・VM | x64: `my-app-vm-1a2b3c`、2 台目以降 `my-app-vm-2-4d5e6f`。arm64: `my-app-vm-arm64-7a8b9c` …（`RUNNER_NAME_PREFIX` で変更可） |

`RUNNER_URL` を変えて `setup.sh` を実行すると新しい名前で起動します。前の名前のスロットは `setup.sh` が止めて消します（前の名前の準備済みイメージのボリュームは、表示されるコマンドで消してください）。

### ネットワークの隔離

VM（job）が通信できるのはインターネットだけです。ルールは nftables で、どれにも当てはまらない通信は破棄します（policy drop）。

| 対象 | 扱い |
| --- | --- |
| プライベート IP・ループバック・リンクローカル（クラウドのメタデータ）・CGNAT・ドキュメント用・マルチキャストなど（下表） | 拒否 |
| ホスト自身のアドレス（公開 IP も含む。`setup.sh` が `.env` の `RUNNER_HOST_ADDRESSES` に書きます） | 拒否 |
| Docker API・Swarm のポート（TCP 2375 / 2376 / 2377 / 4243 / 7946、UDP 4789 / 7946） | 宛先によらず拒否 |
| 外から VM・コンテナへの新しい接続 | 破棄（自分から始めた通信への応答だけ通す） |
| IPv4 / IPv6 以外 | 破棄 |
| 上記以外（インターネット） | 許可 |

| 拒否する範囲 | |
| --- | --- |
| IPv4 | `0.0.0.0/8` `10.0.0.0/8` `100.64.0.0/10` `127.0.0.0/8` `169.254.0.0/16` `172.16.0.0/12` `192.0.0.0/24` `192.0.2.0/24` `192.88.99.0/24` `192.168.0.0/16` `198.18.0.0/15` `198.51.100.0/24` `203.0.113.0/24` `224.0.0.0/4` `240.0.0.0/4` |
| IPv6 | `::/128` `::1/128` `::ffff:0:0/96` `64:ff9b::/96` `64:ff9b:1::/48` `100::/64` `2001:db8::/32` `2001::/23` `2002::/16` `fc00::/7` `fe80::/10` `ff00::/8` |

- **仕組み**: QEMU の VM の通信はすべてコンテナのネットワーク名前空間から出ます。firewall コンテナがその名前空間に nftables のテーブルを置き、vm コンテナはその名前空間を共有します。firewall の `NET_ADMIN` はコンテナ自身の名前空間だけに効き、ホストのファイアウォールには触りません。vm コンテナ（と job）は権限がないのでルールを変更できません
- ルールが入っていないうちは VM を起動しません（vm コンテナが VM を起動する前に毎回確認します）
- 拒否した通信はすぐに失敗します（ICMP 到達不能 / TCP リセット）。タイムアウトを待ちません
- **DNS は LAN に頼りません**: Docker の DNS（`127.0.0.11`。ループバックで許可しているのはここだけ）は、compose の `dns:` に書いた公開 DNS（既定は `1.1.1.1` と `8.8.8.8`）にだけ転送し、ホストの DNS（多くは LAN のルーター）には問い合わせません。この転送はコンテナのネットワーク名前空間から出るので nftables のルールがかかり、LAN の DNS を指定しても届きません。`dns:` がない場合（ホストの DNS を使う設定）は firewall コンテナが起動しません。VM の DNS も QEMU がここに転送します。変えるときは `.env` の `VM_DNS1` / `VM_DNS2`
- LAN 内のレジストリやプロキシなど、使わせたい宛先は `.env` で例外にできます（ホスト自身のアドレスと Docker API のポートは例外にしても拒否のまま）:

```
RUNNER_ALLOW_NETWORKS=192.168.1.10/32,10.0.5.0/24
```

- ホストのアドレスが変わったら（DHCP など）`bash setup.sh` を実行し直してください

### 管理用ネットワークとの分離

Runner の通信は専用の Docker ネットワーク（`<プロジェクト>_runner`）を通り、ホストの管理用ネットワークや他のコンテナとは分かれています。

- 専用ブリッジには firewall コンテナ（と同じ名前空間の vm コンテナ）しかつながりません。IPv6 は無効です。全スロットで 1 つのネットワークを使いますが、各 firewall はプライベート IP 宛てを拒否するので、スロット同士（VM 同士）は通信できません（ICC の無効化はホストに `br_netfilter` が必要になるためしていません）
- ホストの管理用サービス（SSH・Docker API など）には、ホストのどのアドレス宛てでも届きません（上のルール）。外から Runner への接続も受け付けません
- **送信元を分ける**（任意）: `.env` に `RUNNER_EGRESS_IPV4=<ホストのアドレス>` を書いて `bash setup.sh` を実行すると、Runner の通信はそのアドレスから出ます（`docker-compose.override.yml` に書き出します）。専用の NIC や VLAN のアドレスを指定し、ホスト側でポリシールーティングを設定すれば、管理用ネットワークとは別の経路でインターネットに出せます:

```bash
# 例: Runner 用 VLAN 203.0.113.10/24（ゲートウェイ 203.0.113.1、eth1.100）から出す
ip route add default via 203.0.113.1 dev eth1.100 table 100
ip rule add from 203.0.113.10 table 100
```

- Docker がブリッジに割り当てるサブネットが LAN と重なる場合は、Docker デーモンの `default-address-pools` で範囲を変えてください
- 防げないもの: 上流のルーターがポート 53 の DNS を横取りしている場合、DNS はそのルーターに届きます。また、ホストの公開 IP を経由してルーターのポートフォワード先（ヘアピン NAT）や、ルーターの WAN 側のサービスに届く可能性があります

### VM 内の Docker（rootless）

VM 内の Docker は **rootless** で動きます。dockerd は runner ユーザーの systemd ユーザーサービスで、root の dockerd は無効化（mask）してあり、runner は `docker` グループにも入っていません。job は VM の中でも root になれず、`--privileged` のコンテナも runner ユーザーの user namespace の中だけで動きます。

- ランナーと job のステップには `DOCKER_HOST=unix:///run/user/<uid>/docker.sock` を設定してあり、`/var/run/docker.sock` もこのソケットへのリンクです。`docker`・`docker compose`・`docker buildx`・container job・service container はそのまま使えます
- 1024 未満のポートの公開（`-p 80:80`）と ping は使えるようにしてあります。`--cpus` / `--memory` も使えます（cgroup v2 を委譲）
- rootless の制限: カーネルの設定（sysctl・binfmt・モジュール）を変えるコンテナや、ホストのデバイスを直接使うコンテナは動きません。`--network host` は VM ではなく rootless Docker のネットワーク名前空間を指します
- イメージの準備中に rootless Docker が動くことを確認し、動かなければイメージを作りません
- Docker の apt リポジトリの署名鍵は、公表されているフィンガープリント（`9DC8 5822 9FC7 DD38 854A E2D8 8D81 803C 0EBF CD88`）と一致し、ほかの鍵が混ざっていないときだけ使います

### 準備済みイメージ（読み取り専用で共有）

- 準備済みイメージは builder コンテナ（`builder-x64` / `builder-arm64`。使うアーキテクチャの分だけ起動し、専用の `firewall-image` を共有）だけが作り、ボリューム `REPO-runner_golden` に置きます。スロットの vm コンテナはこれを **読み取り専用** でマウントします（書き込める状態でマウントされていたら起動を拒否します）
- そのため、job が VM を抜け出して QEMU を乗っ取っても、次の job が起動するイメージは書き換えられません。スロットのボリューム（`/vm`）には job のディスクしか置かず、job ごとに中身を空にします
- 元になるのは Ubuntu 公式の cloud image（`ubuntu-26.04-server-cloudimg-<amd64|arm64>.img`。公開されている SHA256SUMS で検証）です。イメージを作るときにすべての更新を入れ、**Ubuntu 26.04.1 LTS 以降**（26.04 の最新ポイントリリース）になっていることを確認します。そうでなければイメージを作りません
- 更新は新しいファイル（`golden-<x64|arm64>-<時刻>.qcow2`）を作ってから参照先（`current-<x64|arm64>`）を切り替えます。起動中・実行中の VM は開いたイメージをそのまま使い続けます。ファイルは最新と 1 つ前だけ残します
- イメージの作成はアーキテクチャごとに全スロットで 1 回だけです。エミュレーションのほうは数時間かかることがあり（時間制限なし）、その間そのスロットはイメージを待ちます
- ジョブの VM では apt の自動更新（`apt-daily`・`unattended-upgrades` など）を止めてあります（job の `apt-get` が dpkg のロックを待たないように）。更新はイメージの作り直しで入ります
- ユーザー名前空間の制限（Ubuntu の `kernel.apparmor_restrict_unprivileged_userns`）は GitHub のホストランナーと同じく無効にしてあります（rootless Docker やブラウザのサンドボックスが使うため。隔離の境界は VM です）
- `docker compose down -v` ではイメージのボリュームは消えません（外部ボリュームのため）。消すときは `docker compose down` のあと `docker volume rm REPO-runner_golden`
- 最初は `bash setup.sh` で起動してください（イメージのボリュームとスロットの定義を用意します）。その後の停止・起動は `docker compose stop` / `docker compose start` で全部に効きます

### job ディスクの暗号化

- job のディスク（`job.qcow2`）は QEMU の qcow2 LUKS で暗号化します。鍵はその job のためにランダムに作る 256 ビットで、tmpfs（メモリ）にだけ置き、job が終わったらディスクと一緒に削除します
- 削除した後にホストのストレージ（SSD に残るブロックを含む）から job が書いた内容を読み出すことはできません。ディスクの盗難・廃棄にも有効です。稼働中のホストを乗っ取られた場合（鍵がメモリにある間）は防げません
- 暗号化は QEMU が行うため、ディスク I/O が少し遅くなります。`.env` の `VM_DISK_ENCRYPTION=0` で無効にできます
- 準備済みイメージには秘密情報がないので暗号化しません

### QEMU の権限

- QEMU は vm コンテナの中でも root ではなく、専用ユーザー `qemu`（uid 10001）で動きます。root で起動された場合は起動を拒否します
- `/dev/kvm` はホストの kvm グループ経由で開きます（`setup.sh` が `/dev/kvm` のグループを調べ、`.env` の `KVM_GID` に書きます）
- ディスク（`/vm`・`/golden`）・QEMU のモニタ・job の設定と鍵は qemu ユーザーだけが読み書きできます（`umask 077`、ボリュームは 0700）
- QEMU 自身の seccomp サンドボックス（`-sandbox on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny`）でプロセス起動・権限変更などのシステムコールを禁止し、`-nodefaults` で使わない仮想デバイスを外しています（x86 では起動に必要な VGA だけ残します）。その外側で Docker 既定の seccomp と、AppArmor が有効なホストでは `docker-default` プロファイルがかかります
- firewall コンテナだけは nftables を設定するため root（`NET_ADMIN` のみ、自分の名前空間だけ）ですが、VM からは届きません

## 更新

```bash
git pull
bash setup.sh
```

`setup.sh` がイメージを作り直し、スロットを入れ直します（実行中の job はキャンセルされます）。`guest/` が変わっていれば、VM の準備済みイメージも次の起動で作り直します。古いバージョンからの更新では、次も自動で行います:

- 名前が `RUNNER_URL` 由来に変わる場合: 古い名前のスロット（`gha-runner` など）を止めて削除します。ボリュームは残すので、表示されるコマンドで消してください（中身は作り直せるイメージだけです）
- 既存のボリュームの所有者を qemu ユーザーに変更します
- `.env` の `KVM_GID`・`COMPOSE_PROJECT_NAME`・`GOLDEN_VOLUME`・`RUNNER_HOST_ADDRESSES` を書き換えます。すでにある行はその場で値だけ変え（行の順番やコメントはそのまま）、ない項目は末尾の「Written by setup.sh」の下に追加します。Windows で編集した `.env` の改行（CRLF）は LF に直します
- イメージを共有する前のバージョンからの更新では、builder が新しくイメージを作るまでスロットは待ちます。スロットのボリュームに残っている古いイメージ（`base.qcow2`・`golden.qcow2`）は vm コンテナが起動時に消します
- スロットごとに別の Compose プロジェクト（`REPO-runner-2`・`REPO-runner-arm64`・`REPO-runner-image` など）だったバージョンからの更新では、`setup.sh` がそれらのコンテナを止めて消し（ランナー登録も消えます）、古いスロットのボリューム（`REPO-runner_vm` など。中身は使い捨てのディスクだけ）も消して、1 つのプロジェクトで起動し直します。スロット数は今ある数を引き継ぎます
- Debian のイメージを使っていたバージョンからの更新では、builder が古い Debian のイメージ（`base.qcow2`・`golden-<時刻>.qcow2`・`current`）を消し、Ubuntu 26.04 で作り直します。`.env` の `RUNNER_LABELS` は使わなくなったので消します（ワークフローの `runs-on` を `ubuntu-x64` / `ubuntu-arm64` に書き換えてください）

## 運用

| やりたいこと | コマンド（このディレクトリで） |
| --- | --- |
| 状態 | `docker compose ps`（全スロットと builder） |
| ログ（VM のコンソール） | `docker compose logs -f vm-x64-1`（`vm-x64-2`・`vm-arm64-1` など。`docker compose logs -f` で全部） |
| イメージ作成のログ | `docker compose logs -f builder-x64`（arm64 は `builder-arm64`） |
| 停止 / 起動 | `docker compose stop` / `docker compose start`（実行中の job はキャンセルされ、VM は削除。GitHub のランナー登録は停止の直後に消えます。ホストのシャットダウンも同じ。消せずに残った登録は次の起動時に消します） |
| 再ビルド・再起動 | `bash setup.sh` |
| 完全に削除 | `docker compose down -v` のあと `docker volume rm REPO-runner_golden` |

- job の流れ: JIT 設定を発行 → 使い捨てディスクで VM 起動 → job を 1 つ実行 → VM が電源を切る → ディスクを削除し、GitHub のランナー登録も消す → 次の VM
- 準備済みイメージ（builder が作る `golden-<x64|arm64>-<時刻>.qcow2`。15 分ごとに確認）は Ubuntu 26.04 LTS の更新・rootless Docker・最新の actions/runner を入れたもので、**7 日ごと**（`VM_IMAGE_MAX_AGE_DAYS`）、**runner の新しいリリースが出たとき**、`guest/` **のスクリプトが変わったとき** に作り直します。actions/runner のアーカイブは、リリースに公開されている SHA-256（GitHub のアセットのダイジェストとリリースノート。両方あれば一致が必要）で検証し、一致しなければ展開せずイメージを作りません。バージョンは `.env` の `RUNNER_VERSION` で固定できます（既定は最新）。job はこのイメージを読むだけで、書き込みは使い捨てディスクに行きます
- job を待っている VM も `RUNNER_MAX_HOURS`（既定 24 時間。x64・arm64 共通）で入れ替えます。job がそれより長い場合は値を増やしてください（エミュレーションの arm64 は遅いので注意）。`0` で無制限です
- job ごとに Docker のキャッシュも消えるため、毎回イメージの取得・ビルドを最初から行います。VM の起動に KVM で数十秒、エミュレーションでは数分かかります
- arm64 イメージのビルド（QEMU / binfmt）は VM 内で完結します。binfmt はイメージに最初から登録してあるので、`docker buildx build --platform linux/arm64` はそのまま使えます（`docker/setup-qemu-action` は不要です。rootless では binfmt を登録できず失敗することがあります）
