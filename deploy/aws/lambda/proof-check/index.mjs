// AWS Lambda: runs when a payment proof is uploaded to S3 (event: s3:ObjectCreated:* on proofs/).
// Reads the first bytes of the file and checks they really are a JPG, PNG, WEBP or PDF (a renamed .exe
// or text file fails), then tags the object check=ok|bad. The admin payments page shows the tag.
import { GetObjectCommand, HeadObjectCommand, PutObjectTaggingCommand, S3Client } from '@aws-sdk/client-s3';

const s3 = new S3Client({});
const MAX_BYTES = 5 * 1024 * 1024;

const SIGNATURES = [
  { type: 'jpg', test: (b) => b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff },
  { type: 'png', test: (b) => b.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) },
  { type: 'webp', test: (b) => b.toString('ascii', 0, 4) === 'RIFF' && b.toString('ascii', 8, 12) === 'WEBP' },
  { type: 'pdf', test: (b) => b.toString('ascii', 0, 5) === '%PDF-' },
];

export const handler = async (event) => {
  const results = [];
  for (const record of event.Records || []) {
    const Bucket = record.s3.bucket.name;
    const Key = decodeURIComponent(record.s3.object.key.replace(/\+/g, ' '));
    const head = await s3.send(new HeadObjectCommand({ Bucket, Key }));
    const obj = await s3.send(new GetObjectCommand({ Bucket, Key, Range: 'bytes=0-15' }));
    const first = Buffer.from(await obj.Body.transformToByteArray());
    const match = SIGNATURES.find((s) => s.test(first));
    const ext = Key.split('.').pop().toLowerCase();
    let check = 'ok';
    let reason = `real ${match?.type}`;
    if (!match) [check, reason] = ['bad', 'not an image or PDF'];
    else if (match.type !== ext) [check, reason] = ['bad', `file is ${match.type} but named .${ext}`];
    else if (head.ContentLength > MAX_BYTES) [check, reason] = ['bad', 'larger than 5 MB'];

    await s3.send(new PutObjectTaggingCommand({ Bucket, Key, Tagging: { TagSet: [{ Key: 'check', Value: check }] } }));
    const result = { key: Key, bytes: head.ContentLength, check, reason };
    console.log(JSON.stringify(result)); // goes to CloudWatch Logs
    results.push(result);
  }
  return { checked: results.length, results };
};
