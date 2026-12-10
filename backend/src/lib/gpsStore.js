// GPS pings and each bus's latest position.
// Production: Amazon DynamoDB (DYNAMODB_GPS_TABLE). Local/tests: the location_pings SQL table.
//
// DynamoDB layout, one table:
//   pk = "TRIP#<trip id>"   sk = "PING#<epoch ms, 13 digits>"  -> one GPS ping      (Create, Read)
//   pk = "TRIP#<trip id>"   sk = "LATEST"                      -> where the bus is now (Update on every ping)
//   expiresAt (epoch seconds) -> DynamoDB TTL deletes old pings by itself; admins can delete a trip's GPS (Delete)
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { BatchWriteCommand, DynamoDBDocumentClient, GetCommand, QueryCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';
import { config } from '../config.js';
import { many, one, query } from '../db/index.js';

const TABLE = config.aws.gpsTable;
const doc = TABLE ? DynamoDBDocumentClient.from(new DynamoDBClient({ region: config.aws.region })) : null;
const pk = (tripId) => `TRIP#${tripId}`;
const sk = (t) => `PING#${String(t).padStart(13, '0')}`;

export const gpsStoreKind = () => (TABLE ? `dynamodb:${TABLE}` : 'sql');

// Pings received in the last hour (in memory, for the developer health page)
const recent = [];
function count(n) {
  const now = Date.now();
  for (let i = 0; i < n; i++) recent.push(now);
  while (recent.length && recent[0] < now - 3600000) recent.shift();
}
export function recentPingCounts() {
  const now = Date.now();
  while (recent.length && recent[0] < now - 3600000) recent.shift();
  return { pings_1h: recent.length, pings_1m: recent.filter((t) => t > now - 60000).length };
}

async function batchWrite(requests) {
  for (let i = 0; i < requests.length; i += 25) {
    let items = { [TABLE]: requests.slice(i, i + 25) };
    for (let tries = 0; items && Object.keys(items).length && tries < 6; tries++) {
      if (tries) await new Promise((r) => setTimeout(r, 100 * 2 ** tries));
      const out = await doc.send(new BatchWriteCommand({ RequestItems: items }));
      items = out.UnprocessedItems;
    }
  }
}

/** Create: store pings (sorted oldest first) and move the bus's latest position forward. */
export async function putPings(trip, pings) {
  count(pings.length);
  if (!TABLE) {
    const values = [];
    const params = [];
    for (const p of pings) {
      const b = params.length;
      params.push(trip.id, p.lat, p.lng, p.accuracy ?? null, p.speed ?? null, p.heading ?? null, new Date(p.t).toISOString());
      values.push(`($${b + 1},$${b + 2},$${b + 3},$${b + 4},$${b + 5},$${b + 6},$${b + 7})`);
    }
    await query(`INSERT INTO location_pings (trip_session_id, lat, lng, accuracy, speed, heading, recorded_at) VALUES ${values.join(',')}`, params);
    return;
  }
  const expiresAt = Math.floor(Date.now() / 1000) + config.aws.gpsTtlDays * 86400;
  await batchWrite(
    pings.map((p) => ({
      PutRequest: {
        Item: { pk: pk(trip.id), sk: sk(p.t), lat: p.lat, lng: p.lng, accuracy: p.accuracy ?? null, speed: p.speed ?? null, heading: p.heading ?? null, t: p.t, expiresAt },
      },
    })),
  );
  const last = pings[pings.length - 1];
  try {
    await doc.send(
      new UpdateCommand({
        TableName: TABLE,
        Key: { pk: pk(trip.id), sk: 'LATEST' },
        UpdateExpression: 'SET lat = :lat, lng = :lng, t = :t, routeId = :r, operatorId = :o, expiresAt = :e ADD pingCount :n',
        ConditionExpression: 'attribute_not_exists(t) OR t <= :t', // a late offline batch never moves the bus backwards
        ExpressionAttributeValues: { ':lat': last.lat, ':lng': last.lng, ':t': last.t, ':r': trip.route_id, ':o': trip.operator_id, ':e': expiresAt, ':n': pings.length },
      }),
    );
  } catch (e) {
    if (e.name !== 'ConditionalCheckFailedException') throw e;
  }
}

/** Read: where the bus is now, or null. */
export async function getLatest(trip) {
  if (!TABLE) return trip.last_lat == null ? null : { lat: trip.last_lat, lng: trip.last_lng, t: new Date(trip.last_ping_at).getTime() };
  const out = await doc.send(new GetCommand({ TableName: TABLE, Key: { pk: pk(trip.id), sk: 'LATEST' } }));
  return out.Item ? { lat: out.Item.lat, lng: out.Item.lng, t: out.Item.t } : null;
}

async function queryAll(tripId, { limit, newestFirst = false } = {}) {
  const items = [];
  let start;
  do {
    const out = await doc.send(
      new QueryCommand({
        TableName: TABLE,
        KeyConditionExpression: 'pk = :pk AND begins_with(sk, :p)',
        ExpressionAttributeValues: { ':pk': pk(tripId), ':p': 'PING#' },
        ScanIndexForward: !newestFirst,
        ExclusiveStartKey: start,
        ...(limit ? { Limit: limit - items.length } : {}),
      }),
    );
    items.push(...out.Items);
    start = out.LastEvaluatedKey;
  } while (start && (!limit || items.length < limit));
  return items;
}

/** Read: the last N points, oldest first (the trail on the live map). */
export async function getTrail(tripId, n = 40) {
  if (!TABLE) {
    const rows = await many(`SELECT lat, lng FROM location_pings WHERE trip_session_id = $1 ORDER BY recorded_at DESC LIMIT $2`, [tripId, n]);
    return rows.reverse().map((p) => [p.lat, p.lng]);
  }
  return (await queryAll(tripId, { limit: n, newestFirst: true })).reverse().map((p) => [p.lat, p.lng]);
}

/** Read: every point of a trip, oldest first (trip summary). */
export async function getPath(tripId) {
  if (!TABLE) return many(`SELECT lat, lng, recorded_at FROM location_pings WHERE trip_session_id = $1 ORDER BY recorded_at`, [tripId]);
  return (await queryAll(tripId)).map((p) => ({ lat: p.lat, lng: p.lng, recorded_at: new Date(p.t).toISOString() }));
}

/** Delete: remove all GPS data of a trip. Returns how many items were removed. */
export async function deleteTripGps(tripId) {
  if (!TABLE) {
    const r = await one(`WITH d AS (DELETE FROM location_pings WHERE trip_session_id = $1 RETURNING 1) SELECT count(*)::int AS n FROM d`, [tripId]);
    return r.n;
  }
  const keys = (await queryAll(tripId)).map((p) => ({ pk: p.pk, sk: p.sk }));
  keys.push({ pk: pk(tripId), sk: 'LATEST' });
  await batchWrite(keys.map((Key) => ({ DeleteRequest: { Key } })));
  return keys.length - 1;
}
