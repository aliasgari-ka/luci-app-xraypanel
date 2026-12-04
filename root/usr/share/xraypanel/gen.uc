'use strict';
// Turns /etc/config/xraypanel into Xray's JSON on stdout. Warnings go to stderr.
// With XP_CHECK_NODES=1, each server is tested by Xray on its own and the ones
// Xray rejects are skipped instead of breaking the whole config.

import { cursor } from 'uci';
import * as fs from 'fs';

// XP_UCI_DIR lets the config be generated from another directory, for testing.
const uci = cursor(getenv('XP_UCI_DIR'));
uci.load('xraypanel');

// Keep these in sync with common.sh.
const PORT_REDIR = 12345;
const PORT_SOCKS = 10808;
const PORT_DNS = 10853;
const PORT_METRICS = 10085;
const PORT_TEST = 10900;
const CHECK = '/var/etc/xraypanel/check.json';

// Notes about the link being parsed (for example ignored options), added to the warnings.
let link_notes = [];

function opt(v, d) { return (v == null || v == '') ? d : v; }

function on(v, d) {
	if (v == null || v == '') return d;
	v = lc(`${v}`);
	// Same values as config_get_bool, which firewall.sh uses.
	return v == '1' || v == 'true' || v == 'on' || v == 'yes' || v == 'enabled';
}

function list(v) {
	if (v == null || v == '') return [];
	return type(v) == 'array' ? v : split(trim(v), /[ ,]+/);
}

function urldec(s) {
	if (s == null) return null;
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

function b64(s) {
	if (s == null) return null;
	s = replace(replace(trim(s), /-/g, '+'), /_/g, '/');
	s = replace(s, /=+$/, '');
	while (length(s) % 4) s += '=';
	return b64dec(s);
}

function clean(v) {
	if (type(v) == 'object') {
		let o = {};
		for (let k, x in v) {
			x = clean(x);
			if (x != null) o[k] = x;
		}
		return o;
	}
	if (type(v) == 'array') {
		let a = [];
		for (let x in v) {
			x = clean(x);
			if (x != null) push(a, x);
		}
		return a;
	}
	return (v === '') ? null : v;
}

function parse_query(qs) {
	let q = {};
	for (let kv in split(qs, '&')) {
		if (kv == '') continue;
		let e = index(kv, '=');
		if (e < 0) q[urldec(kv)] = '';
		else q[urldec(substr(kv, 0, e))] = urldec(substr(kv, e + 1));
	}
	return q;
}

function valid_port(p) {
	if (!match(p, /^[0-9]+$/)) return false;
	p = int(p);
	return p > 0 && p < 65536;
}

// ucode drops backslashes inside regex character classes, so this avoids them.
function split_hostport(s) {
	let host, port;
	let m = match(s, /^\[(.+)\]:([0-9]+)$/);
	if (m) {
		host = m[1];
		port = m[2];
	}
	else {
		let c = rindex(s, ':');
		if (c <= 0) return null;
		host = substr(s, 0, c);
		port = substr(s, c + 1);
		if (index(host, ':') >= 0 || index(host, '/') >= 0 || index(host, '[') >= 0) return null;
	}
	if (!valid_port(port)) return null;
	return { host, port: int(port) };
}

function parse_url(link) {
	let m = match(link, /^([a-zA-Z0-9]+):\/\/([^#]*)/);
	if (!m) return null;
	let rest = m[2];
	let u = { scheme: lc(m[1]), query: {} };
	let qi = index(rest, '?');
	if (qi >= 0) {
		u.query = parse_query(substr(rest, qi + 1));
		rest = substr(rest, 0, qi);
	}
	let at = rindex(rest, '@');
	if (at >= 0) {
		u.user = substr(rest, 0, at);
		rest = substr(rest, at + 1);
	}
	// Some apps put a path after host:port (vless://id@host:443/?type=ws); it carries nothing.
	let sl = index(rest, '/');
	if (sl >= 0) rest = substr(rest, 0, sl);
	let hp = split_hostport(rest);
	if (!hp) return null;
	u.host = hp.host;
	u.port = hp.port;
	return u;
}

function stream(net, security, q) {
	net = lc(opt(net, 'tcp'));
	if (net == 'raw') net = 'tcp';
	if (net == 'h2' || net == 'http')
		die('the HTTP/2 (h2) transport was removed in Xray 26; ask for an xhttp link instead');
	if (net == 'splithttp') net = 'xhttp';
	security = lc(opt(security, 'none'));
	if (security == 'xtls') security = 'tls';

	const sni = opt(q.sni, opt(q.serverName, q.peer));
	let ss = { network: net, security: security };

	if (security == 'tls') {
		ss.tlsSettings = {
			serverName: opt(sni, q.host),
			fingerprint: q.fp,
			alpn: q.alpn ? split(q.alpn, ',') : null,
			// Xray 26 replaced allowInsecure with certificate pinning.
			pinnedPeerCertSha256: q.pcs,
			verifyPeerCertByName: q.vcn
		};
		if (!q.pcs && (on(q.allowInsecure, false) || on(q.insecure, false)))
			push(link_notes, 'allowInsecure is not supported by Xray 26 and was ignored; the server certificate must be valid (or add pcs=<sha256> to the link)');
	}
	else if (security == 'reality') {
		if (!q.pbk) die('REALITY link has no public key (pbk)');
		ss.realitySettings = {
			serverName: sni,
			fingerprint: opt(q.fp, 'chrome'),
			publicKey: q.pbk,
			shortId: q.sid,
			spiderX: q.spx
		};
	}
	else if (security != 'none')
		die(`unsupported security "${security}"`);

	switch (net) {
	case 'tcp':
		if (q.headerType == 'http')
			ss.tcpSettings = { header: { type: 'http', request: {
				path: [ opt(q.path, '/') ],
				headers: q.host ? { Host: split(q.host, ',') } : null
			} } };
		break;
	case 'ws':
		ss.wsSettings = { path: opt(q.path, '/'), host: q.host };
		break;
	case 'grpc':
		ss.grpcSettings = { serviceName: opt(q.serviceName, q.path), authority: q.authority, multiMode: q.mode == 'multi' };
		break;
	case 'httpupgrade':
		ss.httpupgradeSettings = { path: opt(q.path, '/'), host: q.host };
		break;
	case 'xhttp':
		ss.xhttpSettings = { path: opt(q.path, '/'), host: q.host, mode: opt(q.mode, 'auto') };
		if (q.extra) {
			let x = null;
			try { x = json(q.extra); } catch (e) {}
			if (type(x) == 'object') ss.xhttpSettings.extra = x;
			else push(link_notes, 'the xhttp "extra" option is not valid JSON and was ignored');
		}
		break;
	case 'kcp':
		ss.kcpSettings = { header: { type: opt(q.headerType, 'none') }, seed: q.seed };
		break;
	default:
		die(`unsupported transport "${net}"`);
	}
	return ss;
}

function parse_vmess(link) {
	let body = substr(link, 8);
	let h = index(body, '#');
	if (h >= 0) body = substr(body, 0, h);
	const raw = b64(body);
	if (raw == null) die('vmess link is not valid base64');
	let j;
	try { j = json(raw); } catch (e) { die('vmess link does not contain valid JSON'); }
	if (type(j) != 'object' || !j.add || !j.port || !j.id) die('vmess link is missing address, port or id');
	if (!valid_port(`${j.port}`)) die('vmess link has an invalid port');
	const sec = (j.tls == 'tls' || j.tls == 'reality') ? j.tls : 'none';
	const q = {
		headerType: j.type, host: j.host, path: j.path, serviceName: j.path,
		sni: j.sni, alpn: j.alpn, fp: j.fp,
		allowInsecure: (j.allowInsecure != null) ? `${j.allowInsecure}` : ((j.insecure != null) ? `${j.insecure}` : null),
		pcs: j.pcs, vcn: j.vcn,
		// v2rayN puts the gRPC mode (gun/multi) in "type".
		mode: opt(j.mode, (j.net == 'grpc') ? j.type : null), pbk: j.pbk, sid: j.sid, spx: j.spx
	};
	return {
		protocol: 'vmess',
		settings: { vnext: [ { address: j.add, port: int(j.port), users: [
			{ id: j.id, alterId: int(opt(j.aid, 0)), security: opt(j.scy, 'auto') }
		] } ] },
		streamSettings: stream(j.net, sec, q)
	};
}

function parse_std(u) {
	const q = u.query;
	if (!u.user) die(`${u.scheme} link has no ${u.scheme == 'trojan' ? 'password' : 'UUID'}`);
	let ob;
	if (u.scheme == 'vless')
		ob = { protocol: 'vless', settings: { vnext: [ { address: u.host, port: u.port, users: [
			{ id: urldec(u.user), encryption: opt(q.encryption, 'none'), flow: q.flow }
		] } ] } };
	else
		ob = { protocol: 'trojan', settings: { servers: [
			{ address: u.host, port: u.port, password: urldec(u.user) }
		] } };
	ob.streamSettings = stream(q.type, opt(q.security, (u.scheme == 'trojan') ? 'tls' : 'none'), q);
	return ob;
}

function parse_ss(link) {
	let body = substr(link, 5);
	let h = index(body, '#');
	if (h >= 0) body = substr(body, 0, h);
	let qi = index(body, '?');
	if (qi >= 0) {
		if (parse_query(substr(body, qi + 1)).plugin)
			die('shadowsocks plugins are not supported');
		body = substr(body, 0, qi);
	}
	body = replace(body, /\/+$/, '');

	let cred, hp;
	let at = rindex(body, '@');
	if (at >= 0) {
		let user = substr(body, 0, at);
		// Some apps percent-encode the base64 padding (%3D).
		let dec = b64(urldec(user));
		cred = (dec != null && index(dec, ':') > 0) ? dec : urldec(user);
		hp = split_hostport(substr(body, at + 1));
	}
	else {
		let dec = b64(body);
		let a = (dec != null) ? rindex(dec, '@') : -1;
		if (a < 0) die('shadowsocks link is not valid');
		cred = substr(dec, 0, a);
		hp = split_hostport(substr(dec, a + 1));
	}
	let c = index(cred, ':');
	if (c <= 0) die('shadowsocks link has no method:password');
	if (!hp) die('shadowsocks link has no valid host:port');
	return {
		protocol: 'shadowsocks',
		settings: { servers: [ { address: hp.host, port: hp.port, method: substr(cred, 0, c), password: substr(cred, c + 1) } ] },
		streamSettings: { network: 'tcp' }
	};
}

function parse_link(link) {
	link = trim(link);
	if (substr(link, 0, 1) == '{') {
		let ob;
		try { ob = json(link); } catch (e) { die('custom outbound is not valid JSON'); }
		if (type(ob) != 'object' || !ob.protocol) die('custom outbound needs a "protocol" field');
		if (ob.streamSettings != null && type(ob.streamSettings) != 'object')
			die('custom outbound: "streamSettings" must be an object');
		if (ob.streamSettings?.sockopt != null && type(ob.streamSettings.sockopt) != 'object')
			die('custom outbound: "streamSettings.sockopt" must be an object');
		return ob;
	}
	let m = match(link, /^([a-zA-Z0-9]+):\/\//);
	let scheme = m ? lc(m[1]) : '';
	switch (scheme) {
	case 'vmess':
		return parse_vmess(link);
	case 'ss':
		return parse_ss(link);
	case 'vless':
	case 'trojan':
		let u = parse_url(link);
		if (!u) die(`${scheme} link has no valid host:port`);
		return parse_std(u);
	default:
		die(`unsupported link type "${scheme || substr(link, 0, 10)}"`);
	}
}

// Asks Xray whether it accepts this outbound on its own. Returns null if it does, else Xray's reason.
function xray_rejects(ob) {
	fs.writefile(CHECK, sprintf('%J', { log: { loglevel: 'none' }, outbounds: [ ob ] }));
	const p = fs.popen(`/usr/bin/xray run -test -c ${CHECK} 2>&1; echo "rc=$?"`, 'r');
	const out = p?.read('all') ?? '';
	p?.close();
	fs.unlink(CHECK);
	if (match(out, /rc=0\s*$/)) return null;
	// "Failed to start: ... > ... > reason": the last part is the actual reason.
	const m = match(out, /Failed to start: [^\n]*/);
	const parts = m ? split(m[0], ' > ') : [];
	return length(parts) > 1 ? trim(parts[length(parts) - 1]) : 'Xray does not accept its settings';
}

function rule(fields, target) {
	let r = { type: 'field' };
	for (let k, v in fields) r[k] = v;
	for (let k, v in target) r[k] = v;
	return r;
}

function is_ipv4(v) {
	let m = match(v, /^([0-9]+)[.]([0-9]+)[.]([0-9]+)[.]([0-9]+)(\/([0-9]+))?$/);
	if (!m) return false;
	// Xray rejects octets with a leading zero (010.0.0.1).
	for (let i = 1; i <= 4; i++)
		if (int(m[i]) > 255 || (length(m[i]) > 1 && substr(m[i], 0, 1) == '0')) return false;
	return m[6] == null || int(m[6]) <= 32;
}

function valid_ports(v) {
	for (let p in split(v, ',')) {
		let r = split(trim(p), '-');
		if (length(r) > 2) return false;
		for (let x in r)
			if (!valid_port(x)) return false;
	}
	return true;
}

const DOMAIN_PREFIX = [ 'geosite', 'domain', 'full', 'keyword', 'regexp', 'ext', 'dotless' ];
const IP_PREFIX = [ 'geoip', 'ext-ip' ];

const main = uci.get_all('xraypanel', 'main') ?? {};
const check_nodes = getenv('XP_CHECK_NODES') == '1';
let warnings = [];
let nodes = [];
// Servers Xray refuses because they are VLESS without TLS; listed in one warning.
let plain_vless = [];
// Opt-in (Settings): use such servers anyway. Xray allows plain VLESS only to a local address, so
// each one gets a local alias name that Xray's DNS maps back to the real address (dns.hosts).
const plain_ok = on(main.allow_plain_vless, false);
let plain_hosts = {};
function is_local_addr(a) {
	return !!match(a, /^(10|127)\.|^192\.168\.|^172\.(1[6-9]|2[0-9]|3[01])\./) ||
		!!match(lc(a), /(^|\.)(localhost|lan|local|internal|home\.arpa)$/);
}
// Subscription of each usable server (tag -> subscription section), for a backup that is a whole subscription.
let node_sub = {};

uci.foreach('xraypanel', 'node', (s) => {
	if (!on(s.enabled, true) || !s.link) return;
	const label = opt(s.label, s['.name']);
	let ob;
	link_notes = [];
	try {
		ob = parse_link(s.link);
	}
	catch (e) {
		push(warnings, `Server "${label}" skipped: ${e.message}`);
		return;
	}
	for (let n in link_notes) push(warnings, `Server "${label}": ${n}`);
	ob.tag = 'node-' + s['.name'];
	ob.streamSettings ??= {};
	ob.streamSettings.sockopt ??= {};
	// Server hostnames are resolved by the router itself, over IPv4.
	ob.streamSettings.sockopt.domainStrategy ??= 'UseIPv4';
	const vu = ob.protocol == 'vless' ? ob.settings?.vnext?.[0] : null;
	if (plain_ok && vu && !is_local_addr(vu.address) && opt(ob.streamSettings.security, 'none') == 'none' &&
	    opt(vu.users?.[0]?.encryption, 'none') == 'none') {
		const real = vu.address, alias = lc(replace(s['.name'], '_', '-')) + '.xp-plain.lan';
		plain_hosts[alias] = real;
		vu.address = alias;
		// Without a host option the HTTP Host header would carry the alias name.
		for (let k in [ 'wsSettings', 'httpupgradeSettings', 'xhttpSettings' ])
			if (ob.streamSettings[k] && !ob.streamSettings[k].host) ob.streamSettings[k].host = real;
	}
	const why = check_nodes ? xray_rejects(clean(ob)) : null;
	if (why) {
		// Xray 26 refuses VLESS that has neither TLS nor VLESS encryption unless the address is
		// local: the UUID and all traffic would cross the internet in plain text.
		if (index(why, 'without TLS or other encryption') >= 0) push(plain_vless, label);
		else push(warnings, `Server "${label}" skipped: ${why}`);
		return;
	}
	push(nodes, ob);
	if (s.sub) node_sub[ob.tag] = s.sub;
});

if (length(plain_vless))
	push(warnings, `${length(plain_vless)} server(s) skipped because they are VLESS without TLS (security=none), ` +
		'which Xray 26 refuses: the connection would not be encrypted. Use the VMess or TLS link of the same server instead, ' +
		'or, for servers you run yourself, turn on "Allow VLESS without TLS" in Settings. ' +
		'Skipped: ' + join(', ', map(plain_vless, l => `"${l}"`)));

if (!length(nodes)) {
	for (let w in warnings) warn(w, '\n');
	warn('No usable server. Add at least one enabled server with a valid link.\n');
	exit(1);
}

// Server hostnames must resolve without going through the proxy itself.
let server_domains = [];
function add_server(addr) {
	if (addr && !is_ipv4(addr) && index(addr, ':') < 0)
		push(server_domains, 'full:' + addr);
}
for (let n in nodes) {
	let st = n.settings ?? {};
	for (let e in (st.vnext ?? [])) add_server(e.address);
	for (let e in (st.servers ?? [])) add_server(e.address);
	// Newer outbound JSON may put the address straight into settings.
	if (type(st.address) == 'string') add_server(st.address);
}
// The real addresses behind the plain VLESS alias names.
for (let a, real in plain_hosts) add_server(real);

// Usable servers of one subscription. Selectors match tag prefixes, so a tag that starts
// another server's tag is left out (it would pull that server in as well).
function sub_tags(sid, except) {
	let t = map(filter(nodes, n => n.tag != except && node_sub[n.tag] == sid), n => n.tag);
	return filter(t, x => !length(filter(nodes, n => n.tag != x && index(n.tag, x) == 0)));
}

let target, backup = null;
if (opt(main.mode, 'balance') == 'single' || length(nodes) == 1) {
	const want = 'node-' + opt(main.node, '');
	if (length(filter(nodes, n => n.tag == want)))
		target = { outboundTag: want };
	else {
		target = { outboundTag: nodes[0].tag };
		if (opt(main.mode, 'balance') == 'single')
			push(warnings, 'The chosen server is missing, disabled or invalid, so the first usable server is used instead.');
	}
	const bk = opt(main.backup, '');
	if (bk != '') {
		// Xray selectors match tag prefixes, so "node-n1" would also pick "node-n12".
		const clash = filter(nodes, n => n.tag != target.outboundTag && index(n.tag, target.outboundTag) == 0);
		if (length(clash))
			push(warnings, `The main server's name is the start of another server's name (${substr(clash[0].tag, 5)}), so there is no backup. Delete and add one of them again to get a new name.`);
		else if (substr(bk, 0, 4) == 'sub:') {
			// Every usable server of one subscription is a backup; the fastest live one takes over.
			const main_tag = target.outboundTag;
			const spares = sub_tags(substr(bk, 4), main_tag);
			if (length(spares)) {
				backup = { main: main_tag, spares };
				target = { balancerTag: 'balancer' };
			}
			else
				push(warnings, 'The backup subscription has no usable server other than the main one, so there is no backup.');
		}
		else if (length(filter(nodes, n => n.tag == 'node-' + bk)) && 'node-' + bk != target.outboundTag) {
			// Main server only, the backup takes over once the observatory marks the main one dead.
			backup = { main: target.outboundTag, spare: 'node-' + bk };
			target = { balancerTag: 'balancer' };
		}
		else
			push(warnings, 'The backup server is missing, disabled, invalid or the same as the main server, so there is no backup.');
	}
}
else {
	target = { balancerTag: 'balancer' };
}

let strategy = opt(main.strategy, 'leastPing');
if (index([ 'leastPing', 'roundRobin', 'random' ], strategy) < 0) {
	push(warnings, `Balancing method "${strategy}" is not supported here; lowest latency is used`);
	strategy = 'leastPing';
}
let probe_interval = int(opt(main.probe_interval, 60));
if (!(probe_interval >= 10 && probe_interval <= 3600)) probe_interval = 60;
const probe_url = opt(main.probe_url, 'https://www.gstatic.com/generate_204');
const dns_on = on(main.dns_enabled, true);
const dns_remote = opt(main.dns_remote, '1.1.1.1');
const dns_direct = opt(main.dns_direct, '8.8.8.8');
// dns_remote is an IP or DNS-over-HTTPS (https://1.1.1.1/dns-query). The local DNS inbound and
// dns-out's pass-through for other query types need a plain IP, so they use the URL's IP.
const dns_remote_ip = match(dns_remote, /^[0-9.]+$/) ? dns_remote :
	(match(dns_remote, /^https:\/\/([0-9.]+)[:\/]/)?.[1] ?? '1.1.1.1');

// dnsmasq's local domains (dhcp "domain", usually "lan").
let local_domains = [];
if (uci.load('dhcp'))
	uci.foreach('dhcp', 'dnsmasq', (s) => {
		const d = opt(s.domain, '');
		if (match(d, /^[A-Za-z0-9.-]+$/) && index(local_domains, 'domain:' + d) < 0)
			push(local_domains, 'domain:' + d);
	});
if (!length(local_domains)) push(local_domains, 'domain:lan');

function outref(name, label) {
	if (name == 'direct' || name == 'block') return { outboundTag: name };
	if (substr(name ?? '', 0, 5) == 'node-') {
		if (length(filter(nodes, n => n.tag == name))) return { outboundTag: name };
		push(warnings, `Rule "${label}" sends traffic to a server that is off, missing or invalid, so it uses the proxy instead`);
	}
	return target;
}

// A network's subnet as a.b.c.d/n, from /etc/config/network ("192.168.3.1/24" or ipaddr plus netmask).
function net_cidr(name) {
	let nc = cursor();
	let a = nc.get('network', name, 'ipaddr');
	if (type(a) == 'array') a = a[0];
	const m = match(a ?? '', /^([0-9]+)[.]([0-9]+)[.]([0-9]+)[.]([0-9]+)(\/([0-9]+))?$/);
	if (!m) return null;
	let bits = m[6] != null ? int(m[6]) : null;
	if (bits == null) {
		bits = 0;
		for (let o in split(nc.get('network', name, 'netmask') ?? '255.255.255.0', '.'))
			for (let v = int(o); v > 0; v = (v << 1) & 255) bits++;
	}
	if (bits < 8 || bits > 32) return null;
	const ip = (((int(m[1]) * 256 + int(m[2])) * 256 + int(m[3])) * 256) + int(m[4]);
	const net = ip - (ip % (1 << (32 - bits)));
	return sprintf('%d.%d.%d.%d/%d', (net >> 24) & 255, (net >> 16) & 255, (net >> 8) & 255, net & 255, bits);
}

// Networks that use their own server instead of the main one: main.net_out holds "network=node-x",
// or "network=sub:<section>" for the fastest live server of a subscription.
// Their traffic that would go through the proxy goes there; direct and block rules still apply.
let net_routes = [], net_balancers = [];
for (let e in list(main.net_out)) {
	const i = index(e, '=');
	if (i < 1) continue;
	const name = substr(e, 0, i), out = substr(e, i + 1);
	const cidr = net_cidr(name);
	if (!cidr) {
		push(warnings, `Network "${name}" has no IPv4 subnet, so its own server is not used`);
		continue;
	}
	if (substr(out, 0, 4) == 'sub:') {
		const sel = sub_tags(substr(out, 4));
		if (!length(sel)) {
			push(warnings, `Network "${name}" uses a subscription with no usable server, so it uses the main server`);
			continue;
		}
		const tag = 'net-' + name;
		push(net_balancers, { tag, sel });
		push(net_routes, { cidr, t: { balancerTag: tag } });
		continue;
	}
	const t = outref(out, 'Network ' + name);
	if (t !== target) push(net_routes, { cidr, t });
}


// Sorts one "match" entry into domain, ip or port. Returns null (with a warning) for bad entries.
// A geosite:/geoip: category missing from the geo files makes Xray reject the whole config,
// so such entries are skipped with a warning. Codes are stored as plain text in the .dat files.
let geo_data = {};
// missing: what to answer when the file is not there.
function geo_has(file, code, missing) {
	if (!(file in geo_data))
		geo_data[file] = fs.readfile(`${getenv('XRAY_LOCATION_ASSET') || '/usr/share/xraypanel/geo'}/${file}.dat`);
	const d = geo_data[file];
	if (d == null) return missing;
	code = uc(split(replace(code, /^!/, ''), '@')[0]);
	if (code == '' || length(code) > 127) return false;
	// Each entry starts with its code as protobuf field 1: 0x0a, length, upper-case code.
	// Matching the length too keeps GOOGLE from matching GOOGLE-CN.
	return index(d, chr(10, length(code)) + code) >= 0;
}

// A real IPv6 address or range: Xray rejects the whole configuration for a bad one.
function valid_ip6(v) {
	let m = match(v, /^([0-9a-fA-F:.]+)(\/([0-9]{1,3}))?$/);
	if (!m || index(m[1], ':') < 0 || (m[3] != null && +m[3] > 128)) return false;
	let a = m[1];
	let v4 = match(a, /^(.*:)([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$/);
	if (v4) {
		for (let i = 2; i <= 5; i++) if (+v4[i] > 255) return false;
		a = v4[1] + '0:0';
	}
	let d = split(a, '::');
	if (length(d) > 2) return false;
	let g = [];
	for (let s in d) if (s != '') push(g, ...split(s, ':'));
	for (let x in g) if (!match(x, /^[0-9a-fA-F]{1,4}$/)) return false;
	return length(d) == 2 ? length(g) <= 7 : length(g) == 8;
}

// Xray uses Go regular expressions: no lookaround or back-references, and a bad one fails it all.
function valid_re(src) {
	if (match(src, /\(\?<?[=!]|\\[1-9]/)) return false;
	try { regexp(src); return true; } catch (e) { return false; }
}

function classify(v, label) {
	v = trim(v);
	if (v == '') return null;
	let m = match(v, /^([a-z-]+):(.+)$/);
	if (match(v, /^[0-9a-fA-F]*:[0-9a-fA-F:.]+(\/[0-9]+)?$/)) {
		if (valid_ip6(v)) return [ 'ip', v ];
		push(warnings, `Rule "${label}": "${v}" is not a valid IPv6 address, ignored`);
		return null;
	}
	if (m && m[1] == 'regexp' && !valid_re(m[2])) {
		push(warnings, `Rule "${label}": "${v}" is not a valid regular expression, ignored`);
		return null;
	}
	if (m && m[1] == 'port') {
		if (valid_ports(m[2])) return [ 'port', m[2] ];
		push(warnings, `Rule "${label}": "${v}" is not a valid port or range, ignored`);
		return null;
	}
	if (m && m[1] == 'geosite' && !geo_has('geosite', m[2], true)) {
		// Categories the main (lite) file lacks come from the extra file, as ext:file:code.
		if (geo_has('geosite_extra', m[2], false)) return [ 'domain', `ext:geosite_extra.dat:${m[2]}` ];
		push(warnings, `Rule "${label}": "${v}" is not in the geo files, ignored (turn on "More geosite categories" in Settings, or check the name)`);
		return null;
	}
	if (m && m[1] == 'geoip' && !geo_has('geoip', m[2], true)) {
		push(warnings, `Rule "${label}": "${v}" is not in the geoip file, ignored`);
		return null;
	}
	if (m && index(IP_PREFIX, m[1]) >= 0) return [ 'ip', v ];
	if (m && index(DOMAIN_PREFIX, m[1]) >= 0) return [ 'domain', v ];
	if (m) {
		push(warnings, `Rule "${label}": unknown type "${m[1]}:" in "${v}", ignored`);
		return null;
	}
	if (match(v, /^[0-9.\/]+$/)) {
		if (is_ipv4(v)) return [ 'ip', v ];
		push(warnings, `Rule "${label}": "${v}" is not a valid IPv4 address or range, ignored`);
		return null;
	}
	return [ 'domain', v ];
}

// Keeps only entries of the wanted kind ('domain' or 'ip').
function entries(vals, kind, label) {
	let out = [];
	for (let v in list(vals)) {
		let c = classify(v, label);
		if (!c) continue;
		if (c[0] == kind) push(out, c[1]);
		else push(warnings, `Rule "${label}": "${v}" does not belong in the ${kind} list, ignored`);
	}
	return out;
}

function portspec(v, what, label) {
	// "1000 - 2000" is one range, not three entries.
	v = replace(join(',', type(v) == 'array' ? v : [ v ?? '' ]), / *- */g, '-');
	v = join(',', list(v));
	if (v == '') return null;
	if (valid_ports(v)) return v;
	push(warnings, `Rule "${label}": ${what} "${v}" is not valid, ignored`);
	return null;
}

let rules = [
	...map(nodes, n => rule({ inboundTag: [ 'test-' + substr(n.tag, 5) ] }, { outboundTag: n.tag })),
	dns_on ? rule({ inboundTag: [ 'dns-in' ] }, { outboundTag: 'dns-out' }) : null,
	rule({ inboundTag: [ 'dns-internal' ], ip: [ dns_direct ] }, { outboundTag: 'direct' }),
	rule({ inboundTag: [ 'dns-internal' ] }, target),
	rule({ inboundTag: [ 'socks-in' ] }, target)
];

// Adds a rule; a rule that sends to the proxy gets one copy in front of it for each network with
// its own server. Rules that already pick devices by source IP are left as they are.
function add_rule(f, t) {
	if (t === target && f.source == null)
		for (let n in net_routes)
			push(rules, rule({ ...f, source: [ n.cidr ] }, n.t));
	push(rules, rule(f, t));
}

// "Basic" lists come first, like in 3x-ui.
for (let b in [ [ 'block_ip', 'ip', 'block', 'Blocked IPs' ], [ 'block_domain', 'domain', 'block', 'Blocked domains' ],
                [ 'direct_ip', 'ip', 'direct', 'Direct IPs' ], [ 'direct_domain', 'domain', 'direct', 'Direct domains' ] ]) {
	const v = entries(main[b[0]], b[1], b[3]);
	if (!length(v)) continue;
	let f = {};
	f[b[1]] = v;
	push(rules, rule(f, { outboundTag: b[2] }));
}

uci.foreach('xraypanel', 'rule', (s) => {
	if (!on(s.enabled, true)) return;
	const label = opt(s.label, s['.name']);
	const t = outref(opt(s.outbound, 'direct'), label);

	// Older rules keep everything in one "match" list; each kind becomes its own rule.
	if (s.match != null && s.domain == null && s.ip == null && s.port == null) {
		let got = { domain: [], ip: [], port: [] };
		for (let v in ((type(s.match) == 'array') ? s.match : split(trim(s.match), / +/))) {
			let c = classify(v, label);
			if (c) push(got[c[0]], c[1]);
		}
		if (!length(got.domain) && !length(got.ip) && !length(got.port)) {
			push(warnings, `Rule "${label}" has nothing to match and was ignored`);
			return;
		}
		if (length(got.domain)) add_rule({ domain: got.domain }, t);
		if (length(got.ip)) add_rule({ ip: got.ip }, t);
		if (length(got.port)) add_rule({ port: join(',', got.port) }, t);
		return;
	}

	// Every filled field must match (AND), as in Xray and 3x-ui, except domain and IP: either one
	// matches (OR), since a site opened by its IP has no domain and would never match both.
	let f = {};
	const dom = entries(s.domain, 'domain', label);
	const ip = entries(s.ip, 'ip', label);
	const src = entries(s.source, 'ip', label);
	if (length(dom)) f.domain = dom;
	if (length(ip)) f.ip = ip;
	if (length(src)) f.source = src;
	const port = portspec(s.port, 'port', label);
	const sport = portspec(s.source_port, 'source port', label);
	if (port) f.port = port;
	if (sport) f.sourcePort = sport;
	if (index([ 'tcp', 'udp', 'tcp,udp' ], s.network) >= 0) f.network = s.network;
	const proto = filter(list(s.protocol), p => index([ 'http', 'tls', 'quic', 'bittorrent' ], p) >= 0);
	if (length(proto)) f.protocol = proto;
	// socks-in is the router's own port (watchdog, geo updates); it always uses the proxy rule above.
	const inb = filter(list(s.inbound), p => p == 'redir-in');
	if (length(inb)) f.inboundTag = inb;
	else if (length(list(s.inbound))) {
		// Dropping the inbound would widen the rule to all LAN traffic, so skip it instead.
		push(warnings, `Rule "${label}" only applies to the router's own SOCKS port, which rules cannot route; ignored`);
		return;
	}
	let attrs = {};
	for (let a in (type(s.attrs) == 'array' ? s.attrs : (s.attrs ? [ s.attrs ] : []))) {
		const i = index(a, '=');
		if (i > 0) attrs[trim(substr(a, 0, i))] = trim(substr(a, i + 1));
		else push(warnings, `Rule "${label}": attribute "${a}" is not key=value, ignored`);
	}
	if (length(attrs)) f.attrs = attrs;

	if (!length(f)) {
		push(warnings, `Rule "${label}" has nothing to match and was ignored`);
		return;
	}
	if (f.domain && f.ip) {
		const byip = { ...f };
		delete f.ip;
		delete byip.domain;
		add_rule(f, t);
		add_rule(byip, t);
	}
	else
		add_rule(f, t);
});

add_rule({ network: 'tcp,udp' }, (opt(main.default_out, 'proxy') == 'direct') ? { outboundTag: 'direct' } : target);

let outbounds = [
	{ tag: 'direct', protocol: 'freedom', streamSettings: { sockopt: { domainStrategy: 'UseIPv4' } } }
];
for (let n in nodes) push(outbounds, n);
push(outbounds, { tag: 'block', protocol: 'blackhole' });
// A and AAAA go to Xray's own DNS; other types (MX, TXT, SRV, ...) go on to dns_remote as they are
// instead of being dropped.
if (dns_on) push(outbounds, { tag: 'dns-out', protocol: 'dns',
	settings: { rules: [ { action: 'hijack', qtype: '1,28' }, { action: 'direct' } ] } });

let balancers = [], probe_sel = [];
if (target.balancerTag) {
	// Selectors are prefixes; a backup pair names the main server exactly.
	const sel = backup?.spares ? [ backup.main, ...backup.spares ] : backup ? [ backup.main ] : [ 'node-' ];
	let strat = { type: backup ? 'leastPing' : strategy };
	// leastLoad ranks live servers by delay * sqrt(cost). The huge cost keeps the main server first
	// while it answers; once it is down the fastest live backup wins. Cost matching is by substring,
	// which the prefix check above makes exact.
	if (backup?.spares)
		strat = { type: 'leastLoad', settings: { expected: 1,
			costs: map(backup.spares, t => ({ regexp: false, match: t, value: 100000000 })) } };
	push(balancers, {
		tag: 'balancer',
		selector: sel,
		strategy: strat,
		// With every server down, keep trying the main one.
		fallbackTag: backup?.spares ? backup.main : backup ? backup.spare : nodes[0].tag
	});
	probe_sel = [ ...sel ];
}
// A network on a whole subscription uses its fastest live server.
for (let b in net_balancers) {
	push(balancers, { tag: b.tag, selector: b.sel, strategy: { type: 'leastPing' }, fallbackTag: b.sel[0] });
	for (let t in b.sel)
		// 'node-' already covers every server.
		if (index(probe_sel, t) < 0 && index(probe_sel, 'node-') < 0) push(probe_sel, t);
}
// Xray needs the observatory for every strategy once fallbackTag is set.
const observatory = length(balancers) ? {
	subjectSelector: probe_sel,
	probeUrl: probe_url,
	probeInterval: `${probe_interval}s`,
	enableConcurrency: true
} : null;
if (!length(balancers)) balancers = null;

const cfg = clean({
	log: {
		loglevel: opt(main.loglevel, 'warning'),
		access: on(main.access_log, false) ? null : 'none'
	},
	// Traffic counters and observatory results over plain HTTP (/debug/vars), so status.uc
	// does not have to start the 30 MB xray binary for every API call.
	metrics: { tag: 'metrics', listen: `127.0.0.1:${PORT_METRICS}` },
	stats: {},
	dns: {
		tag: 'dns-internal',
		queryStrategy: 'UseIPv4',
		hosts: length(plain_hosts) ? plain_hosts : null,
		servers: [
			length(server_domains) ? { address: dns_direct, domains: server_domains, skipFallback: true } : null,
			{ address: dns_direct, domains: [ 'geosite:ir', 'domain:ir' ], skipFallback: true },
			// Router and DHCP host names: "localhost" is the system resolver, which is dnsmasq.
			{ address: 'localhost', domains: local_domains, skipFallback: true },
			dns_remote
		]
	},
	inbounds: [
		// Must listen on the LAN side for the nft redirect; firewall.sh drops direct connections to it.
		{ tag: 'redir-in', port: PORT_REDIR, protocol: 'dokodemo-door',
		  settings: { network: 'tcp', followRedirect: true },
		  sniffing: { enabled: true, destOverride: [ 'http', 'tls' ] } },
		{ tag: 'socks-in', listen: '127.0.0.1', port: PORT_SOCKS, protocol: 'socks', settings: { udp: false } },
		// LAN DNS (port 53) is redirected here by nft, so it listens on the LAN side too; the guard
		// table in firewall.sh drops queries that were not redirected.
		dns_on ? { tag: 'dns-in', port: PORT_DNS, protocol: 'dokodemo-door',
		  settings: { address: dns_remote_ip, port: 53, network: 'tcp,udp' } } : null,
		// One local socks port per server, used by the panel's "Test" button.
		...map(nodes, (n, i) => ({ tag: 'test-' + substr(n.tag, 5), listen: '127.0.0.1', port: PORT_TEST + i,
		  protocol: 'socks', settings: { udp: false } }))
	],
	outbounds,
	routing: { domainStrategy: 'IPIfNonMatch', rules, balancers },
	observatory,
	// No bufferSize: Xray's arm64 default (4 KB per connection) instead of 64 KB.
	policy: { levels: { '0': { handshake: 4, connIdle: 180, uplinkOnly: 1, downlinkOnly: 1 } },
		system: { statsOutboundUplink: true, statsOutboundDownlink: true } }
});

print(sprintf('%J', cfg), '\n');
for (let w in warnings) warn(w, '\n');
