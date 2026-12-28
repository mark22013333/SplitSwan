#!/usr/bin/env python3
import fcntl
import ipaddress
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]
passed = failed = 0

def check(name, value):
    global passed, failed
    print(('✅ ' if value else '❌ ') + name, flush=True)
    if value:
        passed += 1
    else:
        failed += 1

def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)

with tempfile.TemporaryDirectory(prefix='splitswan-company-') as temporary:
    root = Path(temporary)
    state = root / 'state'
    state.mkdir(mode=0o700)
    bin_dir = root / 'bin'
    bin_dir.mkdir()
    commands = root / 'commands'
    charon_env = root / 'charon-env'
    executable(bin_dir / 'pgrep', '#!/bin/sh\nexit 1\n')
    executable(bin_dir / 'swanctl', f'''#!/bin/sh
printf '%s\\n' "$*" >> '{commands}'
case "$*" in *--initiate*) exit 0 ;; esac
exit 0
''')
    executable(bin_dir / 'charon', f'''#!/bin/sh
printf '%s\\n' "${{STRONGSWAN_CONF:-normal}}" >> '{charon_env}'
''')
    worker_text = (REPO / 'tools/external-vpn/company-backend').read_text()
    worker_text = '\n'.join(line for line in worker_text.splitlines() if 'root worker required' not in line)
    worker_text = worker_text.replace('PATH=/usr/bin:/bin:/usr/sbin:/sbin', f'PATH={bin_dir}:/usr/bin:/bin:/usr/sbin:/sbin')
    worker_text = worker_text.replace('SWANCTL="$SS/bin/swanctl"', f'SWANCTL={bin_dir}/swanctl')
    worker_text = worker_text.replace('CHARON="$SS/libexec/ipsec/charon"', f'CHARON={bin_dir}/charon')
    worker_text = worker_text.replace('/var/run/splitswan-external/', str(state) + '/')
    worker = root / 'worker'
    executable(worker, worker_text)
    def run_worker(*args):
        return subprocess.run(['/bin/bash', str(worker), *args], capture_output=True, text=True, timeout=15)
    result = run_worker('dual-mode')
    deadline = time.monotonic() + 3
    while not charon_env.exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    calls = commands.read_text()
    check('dual mode 只載入隔離 connections 與 credentials', result.returncode == 0 and '--load-conns --file ' + str(state / 'swanctl-dual.conf') in calls and '--load-creds --noprompt' in calls and '--load-all' not in calls)
    check('daemon 啟動只使用固定隔離設定', charon_env.read_text().strip() == str(state / 'strongswan-dual.conf'))
    check('dual up 只 initiate 指定公司', run_worker('dual-up', '2').returncode == 0 and '--initiate --child corp --ike vpn2 --timeout 20' in commands.read_text())
    check('dual down 只 terminate 指定公司', run_worker('dual-down', '2').returncode == 0 and '--terminate --ike vpn2 --force --timeout 5' in commands.read_text())
    check('非法 dual slot 拒絕', run_worker('dual-up', '4').returncode != 0)
    calls_before_normal = commands.read_text()
    normal = run_worker('normal-mode')
    normal_calls = commands.read_text()[len(calls_before_normal):]
    check('normal mode 只載入 credentials，不預載自動啟動連線', normal.returncode == 0 and '--load-creds --noprompt' in normal_calls and '--load-all' not in normal_calls and '--load-conns' not in normal_calls)
    check('normal mode 恢復正常 daemon 設定', charon_env.read_text().splitlines()[-1] == 'normal')


    # osx-attr 斷線時刪掉第一個相同的位址；連線期間 DHCP 續租過，刪到的就是路由器派發的那筆
    dns_root = root / 'dns'
    dns_bin = dns_root / 'bin'
    dns_bin.mkdir(parents=True)
    service = '00000000-0000-4000-8000-000000000001'
    executable(dns_bin / 'pgrep', '#!/bin/sh\necho 1\n')
    executable(dns_bin / 'ipconfig', f'#!/bin/sh\n[ "$1" = getpacket ] && cat "{dns_root}/packet"\nexit 0\n')
    executable(dns_bin / 'swanctl', f"""#!/bin/sh
case "$*" in
  *--list-sas*) cat '{dns_root}/sas' ;;
  *--terminate*vpn1*) ( [ -f '{dns_root}/slow' ] && sleep 0.4; cp '{dns_root}/after' '{dns_root}/dns' ) >/dev/null 2>&1 & [ -f '{dns_root}/slow' ] || wait ;;
esac
""")
    executable(dns_bin / 'scutil', f"""#!/usr/bin/env python3
import json, pathlib, sys
root = pathlib.Path('{dns_root}')
loaded = False
pending = None
for line in sys.stdin.read().splitlines():
    words = line.split()
    if words[0] == 'show':
        if words[1].endswith('Global/IPv4'):
            print('<dictionary> {{\\n  PrimaryInterface : ' + (root / 'interface').read_text() + '\\n  PrimaryService : {service}\\n}}')
        else:
            name = 'setup' if words[1].startswith('Setup:') else 'dns'
            value = json.loads((root / name).read_text())
            if value is None:
                print('  No such key')
            else:
                print('<dictionary> {{\\n  SearchDomains : <array> {{\\n    0 : example.test\\n  }}\\n  ServerAddresses : <array> {{')
                for index, address in enumerate(value):
                    print(f'    {{index}} : {{address}}')
                print('  }}\\n}}')
    elif words[0] == 'get':
        loaded = words[1] == 'State:/Network/Service/{service}/DNS'
    elif words[:3] == ['d.add', 'ServerAddresses', '*']:
        pending = words[3:]
    elif words[0] == 'set':
        assert words[1] == 'State:/Network/Service/{service}/DNS'
        assert loaded, '沒有先 get 會遺失 SearchDomains 等欄位'
        (root / 'dns').write_text(json.dumps(pending))
        (root / 'writes').open('a').write('x')
""")
    dns_text = worker_text.replace(str(bin_dir), str(dns_bin))
    dns_worker = dns_root / 'worker'
    executable(dns_worker, dns_text)
    def disconnect(after, before=None, dhcp='192.0.2.53, 198.51.100.53', setup=None, interface='en0', connected=True, slow=False):
        (dns_root / 'dns').write_text(json.dumps(after if before is None else before))
        (dns_root / 'after').write_text(json.dumps(after))
        (dns_root / 'setup').write_text(json.dumps(setup))
        (dns_root / 'interface').write_text(interface)
        (dns_root / 'packet').write_text(f'op = BOOTREPLY\ndomain_name_server (ip_mult): {{{dhcp}}}\nend (none):\n' if dhcp else 'op = BOOTREPLY\n')
        (dns_root / 'sas').write_text('vpn1: #1, ESTABLISHED, IKEv2, x\n' if connected else '')
        (dns_root / 'writes').write_text('')
        (dns_root / 'slow').unlink(missing_ok=True)
        if slow:
            (dns_root / 'slow').touch()
        result = subprocess.run(['/bin/bash', str(dns_worker), 'down'], capture_output=True, text=True, timeout=15)
        assert result.returncode == 0 and result.stdout == 'ok down\n', result
        return json.loads((dns_root / 'dns').read_text()), len((dns_root / 'writes').read_text())
    full = ['192.0.2.53', '198.51.100.53']
    check('斷線刪掉 DHCP 的 DNS 時補回並維持原順序', disconnect(['198.51.100.53'], before=full) == (full, 1))
    check('charon 較晚才刪除 DNS 仍會補回', disconnect(['198.51.100.53'], before=full, slow=True) == (full, 1))
    check('唯一的 DHCP DNS 被刪成空清單時補回', disconnect([], before=['192.0.2.53'], dhcp='192.0.2.53') == (['192.0.2.53'], 1))
    check('補回時保留 IPv6 DNS', disconnect(['198.51.100.53', 'fe80::1%en0'], before=full + ['fe80::1%en0']) == (full + ['fe80::1%en0'], 1))
    check('先前斷線留下的缺漏，再按一次斷線也會補回', disconnect(['198.51.100.53'], connected=False) == (full, 1))
    check('路由器派發 0.0.0.0 時不會反覆寫入', disconnect(full, dhcp='0.0.0.0, 192.0.2.53, 0.0.0.0, 0.0.0.0, 198.51.100.53') == (full, 0))
    check('DNS 完整時不寫入', disconnect(full, before=['192.0.2.53'] + full) == (full, 0))
    check('手動指定 DNS 時不寫入', disconnect(['198.51.100.53'], before=full, setup=['198.51.100.53'])[1] == 0)
    check('有不認得的 IPv4 DNS 時不寫入', disconnect(['203.0.113.9'], before=full)[1] == 0)
    check('主要出口是其他 VPN 時不寫入', disconnect(['198.51.100.53'], before=full, interface='utun5')[1] == 0)
    check('DHCP 沒有派發 DNS 時不寫入', disconnect([], before=['203.0.113.9'], dhcp='')[1] == 0)
    check('DHCP 內容格式異常時不寫入', disconnect(['198.51.100.53'], before=full, dhcp='192.0.2.53, bad;value')[1] == 0)

    coordinator_worker = root / 'coordinator-worker'
    coordinator_calls = root / 'coordinator-calls'
    executable(coordinator_worker, f'''#!/bin/sh
printf '%s\\n' "$*" >> '{coordinator_calls}'
printf 'ok %s\\n' "$1"
''')
    system = (REPO / 'tools/external-vpn/ExternalVPNSystem.swift').read_text()
    system = system.replace('"/var/run/splitswan-external"', json.dumps(str(state)))
    system = system.replace('geteuid() == 0', 'geteuid() == getuid()').replace('info.st_uid == 0', 'info.st_uid == getuid()')
    (root / 'ExternalVPNSystem.swift').write_text(system)
    company = (REPO / 'tools/external-vpn/CompanyVPNSystem.swift').read_text()
    company = company.replace('"/usr/local/libexec/splitswan-company-backend"', json.dumps(str(coordinator_worker)))
    (root / 'CompanyVPNSystem.swift').write_text(company)
    shutil.copyfile(REPO / 'tools/external-vpn/main.swift', root / 'main.swift')
    binary = root / 'coordinator'
    compile_result = subprocess.run(['swiftc', '-module-cache-path', str(REPO / 'build/test-module-cache'), '-o', str(binary), str(REPO / 'Sources/ExternalVPNLogic.swift'), str(REPO / 'Sources/VPNCoexistenceLogic.swift'), str(root / 'ExternalVPNSystem.swift'), str(root / 'CompanyVPNSystem.swift'), str(REPO / 'tools/external-vpn/RootOperationLifetime.swift'), str(root / 'main.swift'), '-framework', 'SystemConfiguration'], capture_output=True, text=True, timeout=180)
    check('真實 coordinator 來源可編譯成隔離 fixture', compile_result.returncode == 0)
    if compile_result.returncode:
        print(compile_result.stderr)
        raise SystemExit(1)
    route_fixture = root / 'route-arguments'
    route_fixture.mkdir()
    (route_fixture / 'main.swift').write_text('''import Foundation
let network = try ExternalIPv4Network("192.0.2.0/24")
let direct = ExternalRoute(network: network, gateway: "link#4", interface: "en0", flags: "US1", nextHopKind: .directInterface)
let gateway = ExternalRoute(network: network, gateway: "192.0.2.1", interface: "en0", flags: "UGS1")
let rows = [ExternalVPNSystem.routeArguments(direct, operation: "add"), ExternalVPNSystem.routeArguments(direct, operation: "delete"), ExternalVPNSystem.routeArguments(gateway, operation: "add")]
print(String(decoding: try JSONEncoder().encode(rows), as: UTF8.self))
''')
    route_compile = subprocess.run(['swiftc', '-module-cache-path', str(REPO / 'build/test-module-cache'), '-o', str(route_fixture / 'probe'), str(REPO / 'Sources/ExternalVPNLogic.swift'), str(REPO / 'Sources/VPNCoexistenceLogic.swift'), str(root / 'ExternalVPNSystem.swift'), str(root / 'CompanyVPNSystem.swift'), str(REPO / 'tools/external-vpn/RootOperationLifetime.swift'), str(route_fixture / 'main.swift'), '-framework', 'SystemConfiguration'], capture_output=True, text=True, timeout=180)
    check('Darwin route 參數 fixture 可編譯', route_compile.returncode == 0)
    if route_compile.returncode:
        print(route_compile.stderr)
        raise SystemExit(1)
    route_result = subprocess.run([str(route_fixture / 'probe')], capture_output=True, text=True, timeout=10)
    route_rows = json.loads(route_result.stdout)
    check('LAN add 使用真正 interface route 與 proto1', route_rows[0] == ['-n', 'add', '-net', '192.0.2.0/24', '-interface', 'en0', '-proto1'])
    check('LAN delete 使用相同 interface route 型態', route_rows[1] == ['-n', 'delete', '-net', '192.0.2.0/24', '-interface', 'en0'])
    check('gateway route 保留既有 ifp 命令', route_rows[2] == ['-n', 'add', '-net', '192.0.2.0/24', '192.0.2.1', '-ifp', 'en0', '-proto1'])
    environment = dict(os.environ, SUDO_UID=str(os.getuid()))
    def run(*args):
        return subprocess.run([str(binary), *args], env=environment, capture_output=True, text=True, timeout=10)
    check('無 external session 時保留 standalone up', run('company-up', '1').stdout == 'ok up\n')
    check('standalone reload 仍由 coordinator 執行', run('company-reload').stdout == 'ok reload\n')
    check('root CLI 拒絕額外參數', run('company-down', 'extra').returncode != 0)
    check('root CLI 拒絕無效 slot', run('company-up', '4').returncode != 0)
    def network(cidr):
        n = ipaddress.IPv4Network(cidr)
        return {'address': {'value': int(n.network_address)}, 'prefix': n.prefixlen}
    owned = {'network': network('203.0.113.0/24'), 'gateway': '192.0.2.1', 'interface': 'en0', 'flags': 'UGS1'}
    snapshot = {'bootID': 'fixture-boot', 'interface': 'en0', 'address': '192.0.2.9', 'gateway': '192.0.2.1', 'localNetwork': network('192.0.2.0/24'), 'routes': [owned], 'dns': [], 'ipv6TunnelDefault': False, 'defaultDNSServers': [], 'defaultDNSDomains': []}
    record = {'owner': os.getuid(), 'baseline': snapshot, 'profile': {'protectedNetworks': [], 'dnsDomains': [], 'dnsMode': 'preserveVPN'}, 'phase': 'active', 'tunnel': 'utun5', 'addedRoutes': [owned], 'dnsChanges': [], 'message': 'fixture active'}
    journal = state / 'session.json'
    def save(value):
        journal.write_text(json.dumps(value))
        journal.chmod(0o600)
    save(record)
    before = journal.read_bytes()
    check('v1 active 無證據不提供公司能力', json.loads(run('status').stdout).get('companyCapability') is None)
    with (state / 'lock').open('r+') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        busy = run('tick')
        value = json.loads(busy.stdout)
        check('root lock busy 對舊 App 保持 active 與路由數', busy.returncode == 0 and value['phase'] == 'active' and value['routeCount'] == 1 and value['busy'])
        refusal = run('company-up', '1')
        check('公司入口同一把鎖且 typed admission busy', refusal.returncode != 0 and refusal.stdout.startswith('admission busy '))
        check('busy 不改 journal bytes', journal.read_bytes() == before)
    before_calls = coordinator_calls.read_text()
    for action in ['company-reload', 'company-reload-settings']:
        check(action + ' 在 active F5 明確拒絕', run(action).stdout.startswith('admission unsupported '))
    check('受保護操作未呼叫 worker', coordinator_calls.read_text() == before_calls)
    check('錯誤操作不改 active journal', journal.read_bytes() == before)
    for phase in ['failed', 'waiting']:
        save(dict(record, phase=phase, addedRoutes=[]))
        blocked_before = journal.read_bytes()
        blocked = run('company-up', '1')
        check(phase + ' 不得降為 standalone 公司連線', blocked.returncode != 0 and blocked.stdout.startswith('admission unsupported ') and coordinator_calls.read_text() == before_calls and journal.read_bytes() == blocked_before)
    save(record)
    journal.chmod(0o644)
    check('journal 0644 拒絕', run('status').returncode != 0)
    journal.chmod(0o600)
    link = state / 'second-link'
    os.link(journal, link)
    check('journal hard link 拒絕', run('status').returncode != 0)
    link.unlink()
    journal.unlink()
    target = root / 'foreign'
    target.write_bytes(before)
    target.chmod(0o600)
    journal.symlink_to(target)
    check('journal symlink 拒絕且目標不變', run('status').returncode != 0 and target.read_bytes() == before)
    journal.unlink()
    record['owner'] += 1
    save(record)
    check('其他使用者 journal 拒絕', run('status').returncode != 0)
    check('未授權 worker 本身維持 root guard', 'root worker required' in (REPO / 'tools/external-vpn/company-backend').read_text())
print(f'通過 {passed}，失敗 {failed}')
raise SystemExit(1 if failed else 0)
