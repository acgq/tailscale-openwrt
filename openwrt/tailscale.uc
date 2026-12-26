#!/usr/bin/env ucode

'use strict';

import { access, popen, readfile } from 'fs';
import { cursor } from 'uci';

const uci = cursor();

function exec(command) {
	let stdout_content = '';
	let p = popen(command, 'r');
	sleep(100);
	if (p == null) {
		return { code: -1, stdout: '', stderr: `Failed to execute: ${command}` };
	}
	for (let line = p.read('line'); length(line); line = p.read('line')) {
		stdout_content = stdout_content+line;
	}
	stdout_content = rtrim(stdout_content);
	stdout_content = split(stdout_content, '\n');

	let exit_code = p.close();
	let stderr_content = '';
	if (exit_code != 0) {
		stderr_content = stdout_content;
	}
	return { code: exit_code, stdout: stdout_content, stderr: stderr_content };
}

function shell_quote(s) {
	if (s == null || s == '') return "''";
	return "'" + replace(s, "'", "'\\''") + "'";
}

const methods = {};

methods.get_status = {
	call: function() {
		let data = {
			status: '',
			version: '',
			TUNMode: false,
			health: '',
			ipv4: "Not running",
			ipv6: "",
			domain_name: '',
			peers: {}
		};
		if (access('/usr/sbin/tailscale')==true || access('/usr/bin/tailscale')==true){ }else{
			data.status = 'not_installed';
			return data;
		}

		let status_json_output = exec('tailscale status --json');
		let peer_map = {};
		if (status_json_output.code == 0 && length(status_json_output.stdout) > 0) {
			try {
				let status_data = json(join('', status_json_output.stdout));
				data.version = status_data?.Version || 'Unknown';
				data.health = (status_data?.Health && length(status_data.Health) > 0) ? status_data.Health[0] : '';
				data.TUNMode = (status_data?.TUN == true);
				if (status_data?.BackendState == 'Running') { data.status = 'running'; }
				if (status_data?.BackendState == 'NeedsLogin') { data.status = 'logout'; }

				data.ipv4 = status_data?.Self?.TailscaleIPs?.[0] || 'No IP assigned';
				data.ipv6 = status_data?.Self?.TailscaleIPs?.[1] || '';
				data.domain_name = status_data?.CurrentTailnet?.Name || '';

				// peers list
				if (status_data?.Peer) {
					for (let p in status_data.Peer) {
						let peer = status_data.Peer[p];
						peer_map[peer.ID || p] = {
							ip: join('<br>', peer?.TailscaleIPs || []),
							hostname: split(peer?.DNSName || '', '.')[0] || peer?.HostName || '',
							ostype: peer?.OS || '',
							online: !!peer?.Online,
							linkadress: (!peer?.CurAddr) ? (peer?.Relay || '') : peer?.CurAddr,
							lastseen: peer?.LastSeen || '',
							exit_node: !!peer?.ExitNode,
							exit_node_option: !!peer?.ExitNodeOption,
							tx: peer?.TxBytes || 0,
							rx: peer?.RxBytes || 0
						};
					}
				}
			} catch (e) { /* ignore */ }
		}

		data.peers = peer_map;
		return data;
	}
};

methods.get_settings = {
	call: function() {
		uci.load('tailscale');
		let result = exec('tailscale get all --json');
		let settings = {};
		if (result.code == 0) {
			try {
				let prefs = json(join('', result.stdout));
				settings = {
					accept_routes: prefs['accept-routes'],
					advertise_exit_node: prefs['advertise-exit-node'],
					advertise_routes: prefs['advertise-routes'] ? split(prefs['advertise-routes'], ',') : [],
					exit_node: prefs['exit-node'] || '',
					exit_node_allow_lan_access: prefs['exit-node-allow-lan-access'],
					shields_up: prefs['shields-up'],
					ssh: prefs.ssh,
					runwebclient: prefs.webclient,
					nosnat: !prefs['snat-subnet-routes']
				};
			} catch (e) { /* The service may be starting. */ }
		}
		settings.dns_mode = uci.get('tailscale', 'settings', 'dns_mode') || 'disabled';
		settings.fw_mode = uci.get('tailscale', 'settings', 'fw_mode') || 'nftables';
		return settings;
	}
};

methods.do_login = {
	args: { form_data: {} },
	call: function(request) {
		const form_data = request.args.form_data;
		let loginargs = [];
		if (form_data == null || length(form_data) == 0) {
			return { error: 'Missing or invalid form_data parameter. Please provide login data.' };
		}

		let status=methods.get_status.call();
		if (status.status != 'logout') {
			return { error: 'Tailscale is already logged in and running.' };
		}
		// --- 1. Prepare and Run Login Command (Once) ---
		const loginserver = trim(form_data.loginserver) || '';
		const loginserver_authkey = trim(form_data.loginserver_authkey) || '';

		if (loginserver!='') {
			push(loginargs,'--login-server '+shell_quote(loginserver));
			if (loginserver_authkey!='') {
				push(loginargs,'--auth-key '+shell_quote(loginserver_authkey));
			}
		}

		// Run the command in the background using /bin/sh -c to handle the '&' correctly
		let login_cmd = 'tailscale login '+join(' ', loginargs);
		popen('/bin/sh -c ' + shell_quote(login_cmd + ' &'), 'r');

		// --- 2. Loop to Check Status for URL ---
		let max_attempts = 15;
		let interval = 2000;

		for (let i = 0; i < max_attempts; i++) {
			let tresult = exec('tailscale status');
			for (let line in tresult.stdout) {
				let trline = trim(line);
				if (index(trline, 'http') != -1) {
					let parts = split(trline, ' ');
					for (let part in parts) {
						if (index(part, 'http') != -1) {
							return { success: true, url: part };
						}
					}
				}
			}
			sleep(interval);
		}
		return { error: 'Could not retrieve login URL from tailscale command after 30 seconds.' };
	}
};

methods.do_logout = {
	call: function() {
		let status=methods.get_status.call();
		if (status.status != 'running') {
			return { error: 'Tailscale is not running. Cannot perform logout.' };
		}

		let logout_result = exec('tailscale logout');
		if (logout_result.code != 0) {
			return { error: 'Failed to logout: ' + logout_result.stderr };
		}
		return { success: true, message: 'Logged out.' };
	}
};

methods.get_subroutes = {
	call: function() {
		try {
			let cmd = 'ip -j route';
			let result = exec(cmd);
			let subnets = [];

			if (result.code == 0 && length(result.stdout) > 0) {
				let routes_json = json(join('',result.stdout));

				for (let route in routes_json) {
					// We need to filter out local subnets
					// 1. 'dst' (target address) is not' default' (default gateway)
					// 2. 'scope' is' link' (indicating directly connected network)
					// 3. It is an IPv4 address (simple judgment: including'.')
					if (route?.dst && route.dst != 'default' && route?.scope == 'link' && index(route.dst,'.') != -1) {
						push(subnets,route.dst);
					}
				}
			}
			return { routes: subnets };
		}
		catch(e) {
			return { routes: [] };
		}
	}
};

methods.setup_firewall = {
	call: function() {
		let result = exec('/etc/init.d/tailscale firewall_sync 2>&1');
		if (result.code != 0)
			return { error: 'Firewall setup failed: ' + join(' ', result.stdout) };

		return { success: true, job: 'idle', changed_network: false,
			message: 'Tailscale firewall is synchronized with UCI access settings.' };
	}
};

// Record that the user asked to disable the service.
//
// The actual stop happens in /etc/init.d/tailscale-settings on the reload
// trigger, which runs right after rpcd commits and *before* it arms the LuCI
// rollback timer. Stopping here would not survive a rollback: rpcd restores
// the config files but never restarts a daemon it did not stop, so the user
// would end up with service_enabled=1 and a dead tunnel. The request file is
// dropped by the reload handler as soon as the config says enabled again.
methods.set_service_enabled = {
	args: { enabled: '' },
	call: function(request) {
		let enabled = request?.args?.enabled;
		if (enabled != '0' && enabled != '1') {
			return { error: 'Invalid enabled value, expected 0 or 1.' };
		}

		if (enabled == '1') {
			let r = exec('rm -f /var/run/tailscale-settings/disable-requested');
			if (r.code != 0) {
				return { error: 'Failed to clear the disable request: ' + join('\n', r.stdout) };
			}
			return { success: true, armed: false };
		}

		// No daemon probe here: get_status shells out to 'tailscale status'
		// and would delay the apply for nothing. A request armed on a box
		// without the tailscale package is simply ignored by the reload
		// handler, which bails out when the init script is missing.
		let r = exec('mkdir -p /var/run/tailscale-settings && touch /var/run/tailscale-settings/disable-requested');
		if (r.code != 0) {
			return { error: 'Failed to arm the disable request: ' + join('\n', r.stdout) };
		}

		return { success: true, armed: true };
	}
};

// Result of the last background firewall setup job.
//
// Read here rather than in the browser so the ACL needs no file rights: the
// ucode plugin runs as root and rpcd only enforces path ACLs on the file
// ubus object.
methods.get_firewall_status = {
	call: function() {
		let path = '/var/run/tailscale-fwsetup.status';
		if (!access(path)) {
			return { success: true, state: 'idle', step: '', message: '', run_id: 0 };
		}
		try {
			let raw = readfile(path);
			if (raw == null) {
				return { success: true, state: 'idle', step: '', message: '', run_id: 0 };
			}
			let lines = split(rtrim(raw, '\n'), '\n');
			return {
				success: true,
				state: lines[0] || 'unknown',
				step: lines[1] || '',
				message: lines[2] || '',
				// the run id is always the last line, so a message that somehow
				// still contains a newline cannot shift it into line 3
				run_id: int(lines[length(lines) - 1]) || 0
			};
		} catch (e) {
			return { success: true, state: 'unknown', step: '', message: 'Unreadable job state: ' + e, run_id: 0 };
		}
	}
};

methods.get_logs = {
	args: { lines: 200 },
	call: function(request) {
		let lines = int(request?.args?.lines) || 200;
		if (lines < 1) lines = 200;
		if (lines > 1000) lines = 1000;
		// Filter first, then take the tail: logread -l would only hand the last
		// N lines of every daemon to grep, so a busy box hides the tailscale
		// records entirely and the log page claims there is nothing to show.
		let cmd = 'logread 2>/dev/null | grep -i -E "tailscale" | tail -n ' + lines;
		let result = exec(cmd);
		if (result.code == 0) {
			return { success: true, logs: result.stdout };
		}
		return { success: false, logs: [], error: join(' ', result.stderr) };
	}
};

return { 'tailscale': methods };
