#!/usr/bin/env python3
"""Two independent Streamable HTTP sessions against a running local stack, or a hosted project with --remote (synthetic data only)."""

import argparse
import hashlib
import http.client
import json
import secrets
import subprocess
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier


def identifier():
    return str(uuid.uuid4())


def principal(agent_id=None):
    agent_id, secret = agent_id or identifier(), secrets.token_hex(32)
    return agent_id, f'wb_{agent_id}_{secret}', hashlib.sha256(secret.encode()).hexdigest(), secret[:8]


TARGET = {'host': '127.0.0.1', 'port': 54321, 'tls': False}


class Client:
    def __init__(self, key):
        connect = http.client.HTTPSConnection if TARGET['tls'] else http.client.HTTPConnection
        self.connection = connect(TARGET['host'], TARGET['port'], timeout=20)
        self.key = key
        self.session = None
        self.protocol = '2025-03-26'
        self.sequence = 0

    def request(self, method, params=None, expected=200, origin=None):
        self.sequence += 1
        payload = {'jsonrpc': '2.0', 'method': method}
        if not method.startswith('notifications/'):
            payload['id'] = self.sequence
        if params is not None:
            payload['params'] = params
        headers = {'Content-Type': 'application/json', 'Accept': 'application/json, text/event-stream',
                   'MCP-Protocol-Version': self.protocol}
        if origin is not None:
            headers['Origin'] = origin
        if self.key:
            headers['Authorization'] = f'Bearer {self.key}'
        if self.session:
            headers['Mcp-Session-Id'] = self.session
        self.connection.request('POST', '/functions/v1/mcp-server/mcp', json.dumps(payload), headers)
        response = self.connection.getresponse()
        self.session = response.getheader('Mcp-Session-Id') or self.session
        assert response.status == expected, (method, response.status, expected)
        data = response.read().decode()
        if expected != 200:
            return None
        if 'text/event-stream' in response.getheader('Content-Type', ''):
            data = next(line[6:] for line in data.splitlines() if line.startswith('data: '))
        result = json.loads(data)
        assert 'result' in result, (method, result.get('error', {}).get('code'))
        return result['result']

    def __enter__(self):
        self.protocol = self.request('initialize', {'protocolVersion': self.protocol, 'capabilities': {},
                                                    'clientInfo': {'name': 'aevum-local-acceptance', 'version': '1'}})['protocolVersion']
        self.request('notifications/initialized', expected=202)
        return self

    def __exit__(self, *_):
        self.connection.close()

    def call(self, tool, args, *, denied=False):
        result = self.request('tools/call', {'name': tool, 'arguments': args})
        assert bool(result.get('isError')) == denied, (tool, 'unexpected result status')
        if denied:
            return None
        return result.get('structuredContent') or json.loads(result['content'][0]['text'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli', required=True, type=Path)
    parser.add_argument('--workdir', required=True, type=Path, help='Local stack directory, or a linked project directory with --remote')
    parser.add_argument('--remote', metavar='PROJECT_REF', help='Hosted project ref; leaves synthetic rows that the operator must remove')
    args = parser.parse_args()
    if args.remote:
        TARGET.update(host=f'{args.remote}.supabase.co', port=443, tls=True)

    def sql(statement):
        command = [str(args.cli.resolve()), 'db', 'query', '--remote', '--yes', statement] if args.remote \
            else [str(args.cli.resolve()), 'db', 'query', statement]
        result = subprocess.run(command, cwd=args.workdir, capture_output=True, text=True, timeout=45)
        if result.returncode:
            raise RuntimeError('Database rejected scenario statement')

    owner, hidden_project = identifier(), identifier()
    browser = Client(None)
    try:
        browser.request('tools/list', expected=403, origin='https://untrusted.example.invalid')
    finally:
        browser.connection.close()
    agent_a, key_a, hash_a, prefix_a = principal()
    agent_b, key_b, hash_b, prefix_b = principal()
    lifecycle_agent, lifecycle_key, lifecycle_hash, lifecycle_prefix = principal()
    client = Client(None)
    try:
        client.request('tools/list', expected=401)
    finally:
        client.connection.close()
    sql(f"""DO $$ DECLARE ws uuid; BEGIN
      INSERT INTO auth.users(id,email) VALUES ('{owner}', '{owner}@example.invalid');
      SELECT id INTO STRICT ws FROM workspaces WHERE owner_id = '{owner}';
      INSERT INTO projects(id,name,slug,workspace_id) VALUES ('{hidden_project}', 'Foreign project', '{hidden_project}', ws);
      INSERT INTO agent_keys(id,name,role,key_hash,key_prefix,is_active,created_by,workspace_id) VALUES
        ('{agent_a}', 'Continuity A', 'manager', '{hash_a}', '{prefix_a}', true, '{owner}', ws),
        ('{agent_b}', 'Continuity B', 'worker', '{hash_b}', '{prefix_b}', true, '{owner}', ws),
        ('{lifecycle_agent}', 'Lifecycle fixture', 'worker', '{lifecycle_hash}', '{lifecycle_prefix}', true, '{owner}', ws);
    END $$;""")
    with Client(key_a) as first:
        project = first.call('manage_projects', {'action': 'create', 'name': f'Continuity {owner[:8]}'})
        project_id, slug = project['id'], project['slug']
        sql(f"""INSERT INTO agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create,can_update)
          SELECT '{agent_a}',id,workspace_id,true,true,true FROM public.projects WHERE id='{project_id}'""")
        grant = first.call('manage_agent_permissions', {'action': 'grant', 'key_id': agent_b, 'permissions': [
            {'project_id': project_id, 'can_read': True, 'can_create': True, 'can_update': True}
        ]})
        assert grant['granted'][0]['agent_key_id'] == agent_b
        sql(f"""INSERT INTO agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create)
          SELECT '{lifecycle_agent}',id,workspace_id,true,true FROM public.projects WHERE id='{project_id}'""")
        task = first.call('add_task', {'project': slug, 'description': 'Verify staging snapshot', 'status': 'todo'})
        task = first.call('update_task', {'task_id': task['id'], 'version': task['version'], 'status': 'blocked'})
        assert task['status'] == 'blocked'
        blocker = first.call('add_task', {'project': slug, 'description': 'Resolve snapshot evidence'})
        first.call('update_task', {'task_id': task['id'], 'version': task['version'], 'status': 'done',
                                   'add_blocked_by': [identifier()]}, denied=True)
        task = first.call('update_task', {'task_id': task['id'], 'version': task['version'], 'status': 'blocked',
                                          'add_blocked_by': [blocker['id']]})
        assert task['status'] == 'blocked'

        def memory(kind, content):
            return first.call('memory_store', {'project_id': project_id, 'scope': 'project', 'kind': kind,
                                               'content': content, 'source': 'Scenario A', 'verification': 'verified',
                                               'idempotency_key': identifier()})

        decision = memory('decision', 'Use an encrypted staging snapshot')
        lesson = memory('lesson', 'Restoration requires a scoped database account')
        continuity = {'project_id': project_id, 'source': 'Scenario A', 'verification': 'reported'}
        checkpoint = first.call('session_checkpoint', continuity | {'content': 'Snapshot verification blocked',
                                                                   'idempotency_key': identifier()})
        handoff = first.call('session_handoff', continuity | {'content': f"Resume staging snapshot task {task['id']}",
                                                             'idempotency_key': identifier()})

    with Client(key_b) as second:
        collected = second.call('context_load', {'project_id': project_id})
        resumed = next(row for row in collected['tasks'] if row['id'] == task['id'])
        assert resumed['status'] == 'blocked'
        listed = second.call('get_tasks', {'project': slug, 'status': 'blocked', 'verbose': True})
        assert next(row for row in listed['tasks'] if row['id'] == task['id'])['blocked_by'] == [blocker['id']]
        ranked = second.call('get_top_tasks', {'project': slug})
        assert task['id'] not in {row['id'] for row in ranked['tasks']}
        assert blocker['id'] in {row['id'] for row in ranked['tasks']}
        blocked = second.call('get_top_tasks', {'project': slug, 'status': 'blocked'})
        assert [row['id'] for row in blocked['tasks']] == [task['id']]
        assert collected['checkpoint']['id'] == checkpoint['id'] and collected['handoff']['id'] == handoff['id']
        assert any(memory['id'] == decision['id'] for memory in collected['memories'])
        found = second.call('memory_search', {'project_id': project_id, 'query': 'scoped database account', 'kind': 'lesson'})
        assert [entry['id'] for entry in found['items']] == [lesson['id']]
        second.call('context_load', {'project_id': hidden_project}, denied=True)
        second.call('memory_store', {'project_id': hidden_project, 'scope': 'project', 'kind': 'decision',
                                     'content': 'Must not persist', 'source': 'Scenario B', 'verification': 'reported',
                                     'idempotency_key': identifier()}, denied=True)
        second.call('memory_search', {'query': 'Valid query', 'workspace_id': owner}, denied=True)
        second.request('tools/call', {'name': 'memory_search', 'arguments': {'query': 'x' * (129 * 1024)}}, expected=413)
        widest_vector = second.call('memory_search', {
            'query': 'scoped database account', 'kind': 'lesson',
            'embedding_model': 'smoke-test', 'embedding': [1] + [0] * 4095,
        })
        assert [item['id'] for item in widest_vector['items']] == [lesson['id']]
        task = second.call('update_task', {'task_id': task['id'], 'version': task['version'], 'status': 'in_progress',
                                           'remove_blocked_by': [blocker['id']]})
        task = second.call('update_task', {'task_id': task['id'], 'version': task['version'], 'status': 'done'})
        evidence = second.call('memory_store', {'project_id': project_id, 'scope': 'project', 'kind': 'evidence',
                                                'content': 'Disposable staging snapshot verified', 'source': 'Scenario B',
                                                'verification': 'verified', 'idempotency_key': identifier()})
        assert task['status'] == 'done' and evidence['authored_by'] == agent_b
        page = second.call('memory_list', {'project_id': project_id})
        assert evidence['id'] in {entry['id'] for entry in page['items']}

    with Client(lifecycle_key) as lifecycle:
        disposable = lifecycle.call('memory_store', {'project_id': project_id, 'scope': 'project', 'kind': 'lesson',
                                                     'content': 'Disposable revision one', 'source': 'Lifecycle fixture',
                                                     'verification': 'reported', 'idempotency_key': identifier()})
        revised = lifecycle.call('memory_update', {'id': disposable['id'], 'expected_version': 1,
                                                   'content': 'Disposable revision two', 'idempotency_key': identifier()})
        assert revised['version'] == 2
        indexed = lifecycle.call('memory_index', {'id': disposable['id'], 'version': 2,
                                                   'embedding_model': 'smoke-test', 'embedding': [1, 0, 0]})
        assert indexed['id'] == disposable['id']
        erased = lifecycle.call('memory_forget', {'id': disposable['id'], 'expected_version': 2,
                                                   'idempotency_key': identifier()})
        assert erased['forgotten'] is True
        lifecycle.call('memory_get', {'id': disposable['id']}, denied=True)

    with Client(key_a) as first:
        pair = [first.call('add_task', {'project': slug, 'description': label})
                for label in ('Concurrent blocker A', 'Concurrent blocker B')]
    ready = Barrier(2, timeout=8)

    def add_opposing_blocker(key, source, target):
        with Client(key) as client:
            ready.wait()
            return client.request('tools/call', {'name': 'update_task', 'arguments': {
                'task_id': source['id'], 'version': source['version'], 'add_blocked_by': [target['id']],
            }})

    with ThreadPoolExecutor(max_workers=2) as executor:
        attempts = [executor.submit(add_opposing_blocker, key, pair[index], pair[1 - index])
                    for index, key in enumerate((key_a, key_b))]
        failures = [result for attempt in attempts if (result := attempt.result()).get('isError')]
    assert len(failures) == 1 and json.loads(failures[0]['content'][0]['text'])['code'] == 'dependency_cycle'
    sql(f"""DO $$ BEGIN
      IF NOT EXISTS(SELECT FROM public.event_log WHERE target_id = '{task['id']}' AND actor_id = '{agent_b}')
        OR EXISTS(SELECT FROM public.task_dependencies WHERE task_id = '{task['id']}')
        OR NOT EXISTS(SELECT FROM public.event_log WHERE target_id = '{task['id']}' AND actor_id = '{agent_b}'
          AND event_type = 'task.dependency_removed')
        OR (SELECT count(*) FROM public.task_dependencies WHERE task_id IN ('{pair[0]['id']}','{pair[1]['id']}')) <> 1
        OR NOT EXISTS(SELECT FROM aevum_private.memory_events WHERE memory_id = '{evidence['id']}' AND agent_id = '{agent_b}')
        OR EXISTS(SELECT FROM aevum_private.memories WHERE project_id = '{hidden_project}')
      THEN RAISE EXCEPTION 'Unexpected continuity audit or hidden record'; END IF;
    END $$;""")

    department = identifier()
    historical_blocker, historical_event = identifier(), identifier()
    sql(f"""DO $$ DECLARE ws uuid; BEGIN
      SELECT workspace_id INTO STRICT ws FROM public.projects WHERE id = '{project_id}';
      INSERT INTO public.departments(id,name,slug,workspace_id) VALUES
        ('{department}','Scoped task reader','{department}',ws);
      UPDATE public.tasks SET department_id = '{department}' WHERE id = '{task['id']}';
      INSERT INTO public.task_dependencies(task_id,blocked_by_task_id,workspace_id,created_by_type,created_by_id)
      VALUES ('{task['id']}','{blocker['id']}',ws,'agent','{agent_a}');
      INSERT INTO public.tasks(id,project_id,workspace_id,description,created_by_type,created_by_id,updated_by_type,updated_by_id,source)
      VALUES ('{historical_blocker}','{hidden_project}',ws,'Other project legacy blocker',
        'agent','{agent_a}','agent','{agent_a}','mcp');
      INSERT INTO public.event_log(id,event_category,target_type,target_id,event_type,field_name,new_value,
        actor_type,actor_id,actor_label,source,workspace_id)
      VALUES ('{historical_event}','task','task','{task['id']}','task.dependency_added','blocked_by',
        to_jsonb('{historical_blocker}'::text),'agent','{agent_a}','Continuity A','mcp',ws);
      UPDATE public.agent_permissions SET department_id = '{department}' WHERE agent_key_id = '{agent_b}';
    END $$;""")
    with Client(key_b) as second, Client(key_a) as first:
        for verbose in (False, True):
            restricted = second.call('get_tasks', {'project': slug, 'status': 'done', 'verbose': verbose})
            visible = next(row for row in restricted['tasks'] if row['id'] == task['id'])
            assert visible['blocked_by'] == [], 'Task list exposed a blocker outside the current department grant'
        second.call('update_task', {'task_id': blocker['id'], 'version': blocker['version'], 'status': 'done'}, denied=True)
        broad = first.call('get_tasks', {'project': slug, 'status': 'done'})
        assert next(row for row in broad['tasks'] if row['id'] == task['id'])['blocked_by'] == [blocker['id']]
        for options in ({}, {'target_type': 'task'}):
            provenance = first.call('get_provenance', {'project': slug, **options})
            historical = next(event for event in provenance['events'] if event['id'] == historical_event)
            assert historical['new_value'] is None, 'Task provenance exposed a legacy blocker in another project'
            assert any(event['new_value'] == blocker['id'] for event in provenance['events']
                       if event['field_name'] == 'blocked_by')
    sql(f"UPDATE public.agent_permissions SET department_id = NULL WHERE agent_key_id = '{agent_b}'")
    sql(f"""INSERT INTO public.agent_permissions(agent_key_id,project_id,department_id,workspace_id,can_assign)
      SELECT '{agent_a}','{project_id}','{department}',workspace_id,true
      FROM public.projects WHERE id='{project_id}'""")
    # The earlier scenario can use the whole per-minute allowance when the runner is fast; the limit itself is tested below.
    sql(f"DELETE FROM public.rate_limits WHERE agent_key_id = '{agent_a}'")
    with Client(key_a) as first:
        assigned = first.call('assign_task', {'project': slug, 'department': department,
                                              'description': 'Follow up on verified evidence'})
        assert assigned['created_by_id'] == agent_a and assigned['department_id'] == department
        revoked = first.call('manage_agent_keys', {'action': 'deactivate', 'key_id': agent_b})
        assert revoked['id'] == agent_b and revoked['is_active'] is False
        issued = first.call('manage_agent_keys', {'action': 'create', 'name': 'Ephemeral MCP fixture'})
        assert issued['role'] == 'worker' and issued['is_active'] is True
        keys = first.call('manage_agent_keys', {'action': 'list'})['keys']
        assert any(row['id'] == issued['key_id'] for row in keys) and all('key_hash' not in row for row in keys)
        renewal = first.call('manage_agent_keys', {'action': 'rotate', 'key_id': agent_b})
        assert renewal['key_id'] == agent_b
    with Client(issued['full_key']) as minted:
        minted.request('tools/list')
    replacement = renewal['full_key']
    inactive = Client(replacement)
    try:
        inactive.request('tools/list', expected=403)
    finally:
        inactive.connection.close()
    sql(f"UPDATE public.agent_keys SET is_active = true WHERE id = '{agent_b}'")
    old_client = Client(key_b)
    try:
        old_client.request('tools/list', expected=401)
    finally:
        old_client.connection.close()
    with Client(replacement) as rotated:
        assert rotated.call('memory_get', {'id': evidence['id']})['authored_by'] == agent_b

    lookup_department, subscription_url = identifier(), f'https://example.invalid/{identifier()}'
    surface_agent, surface_key, surface_hash, surface_prefix = principal()
    sql(f"""INSERT INTO public.agent_keys(id,name,role,key_hash,key_prefix,is_active,created_by,workspace_id)
      SELECT '{surface_agent}','Surface manager','manager','{surface_hash}','{surface_prefix}',true,'{owner}',workspace_id
      FROM public.projects WHERE id='{project_id}'""")
    sql(f"""INSERT INTO public.agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create,can_update)
      SELECT '{surface_agent}',id,workspace_id,true,true,true FROM public.projects WHERE id='{project_id}'""")
    sql(f"""INSERT INTO public.departments(id,name,slug,workspace_id,is_archived)
      SELECT '{lookup_department}','Lookup department','lookup-{lookup_department[:8]}',workspace_id,false
      FROM public.projects WHERE id='{project_id}'""")
    sql(f"""INSERT INTO public.agent_permissions(agent_key_id,project_id,department_id,workspace_id,can_read)
      SELECT '{surface_agent}','{hidden_project}','{lookup_department}',workspace_id,true
      FROM public.projects WHERE id='{project_id}'""")
    with Client(surface_key) as manager:
        placed = manager.call('add_task', {'project': slug, 'department': f'lookup-{lookup_department[:8]}',
                                           'description': 'Resolve a department through the restricted login'})
        assert placed['department_id'] == lookup_department
        sql(f"""UPDATE public.app_settings SET department_required = true
          WHERE workspace_id=(SELECT workspace_id FROM public.projects WHERE id='{project_id}')""")
        manager.call('add_task', {'project': slug, 'description': 'Department is now required'}, denied=True)
        assert manager.call('info', {})['permissions']['department_required'] is True
        sql(f"""UPDATE public.app_settings SET department_required = false
          WHERE workspace_id=(SELECT workspace_id FROM public.projects WHERE id='{project_id}')""")
        subscription = manager.call('subscribe', {'action': 'create', 'project': slug, 'url': subscription_url,
                                                  'event_types': ['task.completed']})
        assert len(subscription['secret']) == 64 and subscription['url'] == subscription_url
        manager.call('subscribe', {'action': 'create', 'project': slug, 'url': 'http://example.invalid/insecure'}, denied=True)
        listed = manager.call('subscribe', {'action': 'list'})['subscriptions']
        assert [row['id'] for row in listed] == [subscription['id']] and all('secret' not in row for row in listed)
        discovered = manager.call('discover_agents', {'project': slug})['agents']
        assert agent_b in {row['id'] for row in discovered} and 'key_hash' not in json.dumps(discovered)
        manager.call('subscribe', {'action': 'delete', 'subscription_id': subscription['id']})
        assert manager.call('subscribe', {'action': 'list'})['subscriptions'] == []
    with Client(replacement) as worker:
        worker.call('subscribe', {'action': 'list'}, denied=True)
        worker.call('discover_agents', {'project': slug}, denied=True)
    for attempt in range(10):
        try:
            sql(f"""DO $$ BEGIN
              IF NOT EXISTS (SELECT FROM public.request_log WHERE agent_key_id = '{surface_agent}' AND status = 'ok')
              THEN RAISE EXCEPTION 'Request log is empty'; END IF;
            END $$;""")
            break
        except RuntimeError:
            if attempt == 9:
                raise
            time.sleep(0.5)

    # Pin the boundary test to one real minute without weakening runtime limits.
    seconds_remaining = 60 - time.time() % 60
    if seconds_remaining < 4:
        time.sleep(seconds_remaining + 0.1)
    sql(f"""INSERT INTO public.rate_limits(agent_key_id,window_start,request_count)
      VALUES ('{lifecycle_agent}',date_trunc('minute',now()),29)
      ON CONFLICT (agent_key_id,window_start) DO UPDATE SET request_count=excluded.request_count""")
    limiter = Client(lifecycle_key)
    try:
        limiter.request('tools/list')
        sql(f"""DO $$ BEGIN
          IF (SELECT request_count FROM public.rate_limits WHERE agent_key_id='{lifecycle_agent}'
              AND window_start=date_trunc('minute',now())) IS DISTINCT FROM 30
          THEN RAISE EXCEPTION 'One accepted MCP request did not consume exactly one allowance'; END IF;
        END $$;""")
        limiter.request('tools/list', expected=429)
    finally:
        limiter.connection.close()
    print('PASS: independent MCP sessions, scoped task assignment and resumption, handoff, denials, and audit persistence')


if __name__ == '__main__':
    main()
