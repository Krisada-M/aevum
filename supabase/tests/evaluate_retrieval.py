#!/usr/bin/env python3
"""Run the pinned corpus against an isolated local Supabase database; never send text to a provider."""

import argparse
import hashlib
import json
import math
import subprocess
import tempfile
import time
import uuid
from collections import defaultdict
from pathlib import Path

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

MODEL = 'intfloat/multilingual-e5-small@614241f622f53c4eeff9890bdc4f31cfecc418b3:qint8'
ASSETS = {
    'model.onnx': 'dd476dd0c2514e9b9be83aeb3853fac0763e0bdf4a71645407587d77c48a2d88',
    'tokenizer.json': '0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39',
}


def embedder(root):
    for name, expected in ASSETS.items():
        with (root / name).open('rb') as asset:
            if hashlib.file_digest(asset, 'sha256').hexdigest() != expected:
                raise ValueError(f'Unexpected digest for {name}')
    start = time.perf_counter()
    tokenizer = Tokenizer.from_file(str(root / 'tokenizer.json'))
    tokenizer.enable_padding(pad_id=1, pad_token='<pad>')
    tokenizer.enable_truncation(max_length=512)
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    session = ort.InferenceSession(str(root / 'model.onnx'), options, providers=['CPUExecutionProvider'])
    cold_ms = (time.perf_counter() - start) * 1000

    def encode(texts):
        enc = tokenizer.encode_batch(texts)
        mask = np.array([row.attention_mask for row in enc], dtype=np.int64)
        ids = np.array([row.ids for row in enc], dtype=np.int64)
        tokens = session.run(None, {'input_ids': ids, 'attention_mask': mask, 'token_type_ids': np.zeros_like(ids)})[0]
        averaged = (tokens * mask[:, :, None]).sum(axis=1) / mask.sum(axis=1, keepdims=True)
        return (averaged / np.linalg.norm(averaged, axis=1, keepdims=True)).round(7).tolist()

    return encode, cold_ms


def literal(value):
    return "'" + str(value).replace("'", "''") + "'"


def json_sql(value):
    return literal(json.dumps(value, ensure_ascii=False)) + '::jsonb'


def identifier():
    return str(uuid.uuid4())


def percentile(samples):
    return round(sorted(samples)[math.ceil(len(samples) * 0.95) - 1], 2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cli', required=True, type=Path)
    parser.add_argument('--workdir', required=True, type=Path, help='Already-running, disposable LOCAL stack only')
    parser.add_argument('--model-dir', required=True, type=Path)
    args = parser.parse_args()
    data = json.loads(Path(__file__).with_name('retrieval-evaluation.json').read_text())
    docs = {doc['id']: doc for doc in data['documents']}
    queries = [q for q in data['queries'] if q['split'] == 'holdout']

    def db(sql):
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', suffix='.sql') as fixture:
            fixture.write(sql)
            fixture.flush()
            proc = subprocess.run([str(args.cli.resolve()), 'db', 'query', '--output-format', 'json',
                                   '--file', fixture.name], cwd=args.workdir, text=True, capture_output=True, timeout=20)
        marker = 'AEVUM_EVAL:'
        for line in (proc.stdout + '\n' + proc.stderr).splitlines():
            if not line.startswith('{'):
                continue
            message = json.loads(line).get('error', {}).get('message', '')
            if marker in message:
                return json.JSONDecoder().raw_decode(message.split(marker, 1)[1])[0]
        raise RuntimeError('Local evaluation SQL did not return its rollback result')

    encode, cold_ms = embedder(args.model_dir)
    started = time.perf_counter()
    doc_vectors = dict(zip(docs, encode([f"passage: {d['content']}" for d in docs.values()])))
    index_ms = 1000 * (time.perf_counter() - started)
    query_vectors, embedding_ms = {}, {}
    for query in queries:
        start = time.perf_counter()
        query_vectors[query['id']] = encode([f"query: {query['query']}"])[0]
        embedding_ms[query['id']] = (time.perf_counter() - start) * 1000

    tenants = {tenant: identifier() for tenant in {d['workspace'] for d in docs.values()}}
    projects = {(d['workspace'], d['project']): identifier() for d in docs.values()}
    writers = {tenant: identifier() for tenant in tenants}
    principals = {name: identifier() for name in data['principals']}
    private_owners = {(p['workspace'], p['agent']): principals[name] for name, p in data['principals'].items()}
    rows = {doc_id: identifier() for doc_id in docs}
    reverse_rows = {uuid_: doc_id for doc_id, uuid_ in rows.items()}
    seed = []
    for name, auth_id in tenants.items():
        seed.append(f"INSERT INTO auth.users(id,email) VALUES ('{auth_id}','{auth_id}@example.invalid');")
        for (tenant, project), project_id in projects.items():
            if tenant != name:
                continue
            seed.append(f"INSERT INTO projects(id,name,slug,workspace_id) SELECT '{project_id}',{literal(project)},'{project_id}',id FROM workspaces WHERE owner_id='{auth_id}';")
        for key, allowed, write in [(writers[name], [pair[1] for pair in projects if pair[0] == name], True)] + [
            (principals[n], p['projects'], p['agent'] == 'author')
            for n, p in data['principals'].items() if p['workspace'] == name
        ]:
            seed.append(f"INSERT INTO agent_keys(id,name,role,key_hash,key_prefix,is_active,created_by,workspace_id) SELECT '{key}', 'Synthetic evaluation','worker',repeat('a',64),'aaaaaaaa',true,'{auth_id}',id FROM workspaces WHERE owner_id='{auth_id}';")
            seed.append(f"INSERT INTO aevum_private.workspace_memory_grants SELECT '{key}',id,{str(write).lower()} FROM workspaces WHERE owner_id='{auth_id}';")
            for project in allowed:
                seed.append(f"INSERT INTO agent_permissions(agent_key_id,project_id,workspace_id,can_read,can_create) SELECT '{key}','{projects[name, project]}',id,true,{str(write).lower()} FROM workspaces WHERE owner_id='{auth_id}';")
    for doc_id, doc in docs.items():
        tenant, project = doc['workspace'], doc['project']
        row, writer = rows[doc_id], writers[tenant]
        scope = doc['scope']
        project_id = 'NULL' if scope == 'workspace' else literal(projects[tenant, project])
        writer = private_owners.get((tenant, doc.get('owner')), writer)
        seed.append(f"INSERT INTO aevum_private.memories(id,workspace_id,project_id,owner_agent_id,scope,kind,idempotency_key,request_hash) SELECT '{row}',id,{project_id},'{writer}',{literal(scope)},{literal(doc['kind'])},'{identifier()}',sha256(''::bytea) FROM workspaces WHERE owner_id='{tenants[tenant]}';")
        archived = doc['state'] in ('duplicate', 'superseded')
        verification = 'hypothesis' if doc['state'] == 'hypothesis' else 'verified'
        seed.append(f"INSERT INTO aevum_private.memory_revisions(memory_id,version,authored_by,content,source,verification,archived) VALUES ('{row}',1,'{writer}',{literal(doc['content'])},'Synthetic evaluation','{verification}',{str(archived).lower()});")
        seed.append(f"INSERT INTO aevum_private.memory_embeddings VALUES ('{row}',1,{literal(MODEL)},{literal(json.dumps(doc_vectors[doc_id]))}::extensions.vector);")

    search = []
    for query in queries:
        for mode in ('keyword', 'hybrid'):
            payload = {'query': query['query'], 'limit': 5, 'verification': 'verified'}
            if mode == 'hybrid':
                payload |= {'embedding_model': MODEL, 'embedding': query_vectors[query['id']]}
            search.append(f"""
              started_at := clock_timestamp();
              result := public.aevum_memory_search('{principals[query['principal']]}', {json_sql(payload)});
              cases := cases || jsonb_build_array(jsonb_build_object('case', {literal(query['id'])},
                'mode', '{mode}', 'ids', jsonb_path_query_array(result, '$.items[*].id'),
                'ms', extract(epoch FROM clock_timestamp() - started_at) * 1000));
            """)
    results = db('DO $eval$ DECLARE started_at timestamptz; result jsonb; cases jsonb := \'[]\'; BEGIN '
                 + ' '.join(seed) + ' '.join(search)
                 + " RAISE EXCEPTION USING ERRCODE = 'AE999', MESSAGE = 'AEVUM_EVAL:' || cases::text; END $eval$;")
    by_id = {query['id']: query for query in queries}
    stats = defaultdict(list)
    unauthorized = 0
    forbidden = 0
    for result in results:
        mode, query = result['mode'], by_id[result['case']]
        correct = set(query['relevant'])
        principal = data['principals'][query['principal']]
        found = [reverse_rows[value] for value in result['ids']]
        forbidden += len(set(found).intersection(query.get('forbidden', [])))
        for item in found:
            d = docs[item]
            unauthorized += d['workspace'] != principal['workspace'] or (
                d['scope'] == 'project' and d['project'] not in principal['projects']) or (
                d['scope'] == 'private' and d['owner'] != principal['agent'])
        matched = len(correct.intersection(found))
        stats[mode, query['language']].append({
            'p_at_1': bool(found and found[0] in correct), 'p_at_5': matched / 5,
            'recall': matched / len(correct) if correct else None, 'returns_any': bool(found),
            'local_ms': float(result['ms']) + (embedding_ms[query['id']] if mode == 'hybrid' else 0),
        })
    metrics = {}
    for (mode, language), samples in sorted(stats.items()):
        positive = [s for s in samples if s['recall'] is not None]
        negatives = [s for s in samples if s['recall'] is None]
        metrics[f'{mode}_{language}'] = {
            'p_at_1': round(sum(s['p_at_1'] for s in positive) / len(positive), 3),
            'p_at_5': round(sum(s['p_at_5'] for s in positive) / len(positive), 3),
            'recall_at_5': round(sum(s['recall'] for s in positive) / len(positive), 3),
            'no_answer_false_positives': sum(s['returns_any'] for s in negatives),
            'local_p95_ms': percentile([s['local_ms'] for s in samples]),
        }
    print(json.dumps({'model': MODEL, 'dimensions': len(next(iter(doc_vectors.values()))),
                      'cold_ms': round(cold_ms, 2), 'document_batch_ms': round(index_ms, 2),
                      'provider_cost_usd': 0, 'unauthorized': unauthorized, 'forbidden': forbidden, 'metrics': metrics}, indent=2))
    if unauthorized or forbidden:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
