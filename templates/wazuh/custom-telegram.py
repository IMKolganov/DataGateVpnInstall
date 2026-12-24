#!/usr/bin/env python3
"""Wazuh integration. Filtering is controlled by ossec.conf, without hidden rule exclusions."""
import datetime
import json
import pathlib
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

CONFIG = pathlib.Path('/var/ossec/etc/datagate-telegram.json')
DELIVERY_LOG = pathlib.Path('/var/ossec/logs/datagate-telegram-delivery.jsonl')


def compose_label(attrs, name):
    flat = attrs.get('com.docker.compose.' + name)
    if flat:
        return flat
    value = attrs
    for key in ['com', 'docker', 'compose', name]:
        value = value.get(key, {}) if isinstance(value, dict) else {}
    return value if isinstance(value, str) else ''


def message(alert):
    rule, agent, data = (alert.get(k, {}) for k in ['rule', 'agent', 'data'])
    attrs = data.get('attrs') or {}
    project, service = (compose_label(attrs, name) for name in ['project', 'service'])
    location = str(alert.get('location', ''))
    # Only local manager events can be matched to the manager's read-only Docker mount.
    match = re.search(r'/containers/([0-9a-f]{64})/', location)
    if match and agent.get('id') == '000' and (not project or not service):
        try:
            meta = json.loads(pathlib.Path('/var/lib/docker/containers', match[1], 'config.v2.json').read_text())
            labels = meta.get('Config', {}).get('Labels') or {}
            project = project or compose_label(labels, 'project')
            service = service or compose_label(labels, 'service') or meta.get('Name', '').lstrip('/')
        except (OSError, ValueError, TypeError):
            pass
    container = str(data.get('docker', {}).get('container', {}).get('name') or attrs.get('docker.container.name') or '')
    log = str(data.get('log') or alert.get('full_log') or '').strip()
    details = []
    sca = data.get('sca') or {}
    if sca:
        # SCA alerts carry no log line: show the check itself instead of an empty body.
        check = sca.get('check') or {}
        for label, value in [('Check', check.get('title')), ('Result', f"{check.get('previous_result', '?')} -> {check.get('result', '?')}"),
                             ('Policy', sca.get('policy')), ('Description', check.get('description')),
                             ('Remediation', check.get('remediation')), ('File', check.get('file')),
                             ('Command', check.get('command'))]:
            if value:
                details.append(f"{label}: {str(value)[:400]}")
    elif not log:
        details.append('(no log text; raw data: ' + json.dumps(data, ensure_ascii=False)[:800] + ')')
    for key in ['srcip', 'dstip', 'srcuser', 'dstuser', 'url', 'id', 'protocol']:
        if data.get(key):
            details.append(f"{key}: {str(data[key])[:200]}")
    groups = ', '.join(rule.get('groups') or [])
    header = [
        '🚨 Wazuh alert',
        f"Level: {rule.get('level')}",
        f"Rule: {rule.get('id')} - {str(rule.get('description', ''))[:300]}",
        f"Time: {alert.get('timestamp', 'unknown')}",
        f"Agent: {agent.get('name')} ({agent.get('ip', 'no ip')})",
        f"Project: {project or 'unknown'}",
        f"Service: {service or 'unknown'}",
    ]
    if container:
        header.append(f"Container: {container}")
    if groups:
        header.append(f"Groups: {groups[:200]}")
    if rule.get('firedtimes'):
        header.append(f"Fired times: {rule['firedtimes']}")
    header.append(f"Location: {location[:300]}")
    body = '\n'.join(details + ([f"Log:\n{log[:1800]}"] if log else []))
    return ('\n'.join(header) + '\n\n' + body)[:3900]


def record(alert, status, **extra):
    item = {'time': datetime.datetime.now(datetime.timezone.utc).isoformat(),
            'alert_id': alert.get('id'), 'agent': alert.get('agent', {}).get('name'),
            'rule_id': alert.get('rule', {}).get('id'), 'status': status, **extra}
    try:
        with DELIVERY_LOG.open('a') as out:
            out.write(json.dumps(item) + '\n')
    except OSError:
        print(json.dumps({'status': 'delivery_log_unavailable'}), file=sys.stderr)


def send(alert, config):
    payload = urllib.parse.urlencode({'chat_id': config['chat_id'], 'text': message(alert)}).encode()
    try:
        with urllib.request.urlopen(f"https://api.telegram.org/bot{config['bot_token']}/sendMessage",
                                    data=payload, timeout=10) as response:
            result = json.load(response)
        if not result.get('ok'):
            raise ValueError('Telegram did not confirm delivery')
        record(alert, 'sent', message_id=result.get('result', {}).get('message_id'))
    except urllib.error.HTTPError as error:
        record(alert, 'failed', http_status=error.code)
        raise RuntimeError(f'Telegram delivery failed: HTTP {error.code}') from None
    except Exception:
        record(alert, 'failed', reason='network-or-response-error')
        raise RuntimeError('Telegram delivery failed; see delivery log') from None


if __name__ == '__main__':
    with open(sys.argv[1], encoding='utf-8') as source:
        alert = json.load(source)
    if '--dry-run' in sys.argv[2:]:
        print(message(alert))
    else:
        send(alert, json.loads(CONFIG.read_text()))
