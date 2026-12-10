// Payment proof uploads.
// Production: Amazon S3 (S3_BUCKET), key "proofs/<uuid>.<ext>". A Lambda function checks every new file
// and tags it check=ok|bad; the admin payments page shows that result. Local/tests: the uploads folder.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import multer from 'multer';
import { GetObjectCommand, GetObjectTaggingCommand, PutObjectCommand, S3Client } from '@aws-sdk/client-s3';
import { config } from '../config.js';
import { HttpError } from './http.js';

const BUCKET = config.aws.s3Bucket;
const s3 = BUCKET ? new S3Client({ region: config.aws.region }) : null;
if (!BUCKET) fs.mkdirSync(config.uploadDir, { recursive: true });

export const proofStoreKind = () => (BUCKET ? `s3:${BUCKET}` : 'disk');

const ALLOWED = { 'image/jpeg': '.jpg', 'image/png': '.png', 'image/webp': '.webp', 'application/pdf': '.pdf' };
const newName = (mimetype) => `${crypto.randomUUID()}${ALLOWED[mimetype] || ''}`;

const upload = multer({
  storage: BUCKET
    ? multer.memoryStorage()
    : multer.diskStorage({ destination: config.uploadDir, filename: (req, file, cb) => cb(null, newName(file.mimetype)) }),
  limits: { fileSize: 5 * 1024 * 1024, files: 1 },
  fileFilter: (req, file, cb) => {
    if (ALLOWED[file.mimetype]) cb(null, true);
    else cb(new HttpError(400, 'Proof must be a JPG, PNG, WEBP image or a PDF.'));
  },
});

/** Middleware: accept one file in `field`; afterwards req.file.filename is what to store in the database. */
export const proofUpload = {
  single: (field) => [
    upload.single(field),
    async (req, res, next) => {
      if (!BUCKET || !req.file) return next();
      try {
        const key = `proofs/${newName(req.file.mimetype)}`;
        await s3.send(
          new PutObjectCommand({ Bucket: BUCKET, Key: key, Body: req.file.buffer, ContentType: req.file.mimetype, ServerSideEncryption: 'AES256' }),
        );
        req.file.filename = key;
        req.file.buffer = undefined;
        next();
      } catch (e) {
        next(e);
      }
    },
  ],
};

const safeLocal = (name) => !!name && !name.includes('/') && !name.includes('\\') && !name.includes('..');
const isS3Key = (name) => /^proofs\/[0-9a-f-]{36}\.(jpg|png|webp|pdf)$/.test(name || '');

/** Stream a stored proof to the response. Returns false if it does not exist. */
export async function sendProof(res, name) {
  res.set('Cache-Control', 'private, no-store');
  if (isS3Key(name) && s3) {
    try {
      const obj = await s3.send(new GetObjectCommand({ Bucket: BUCKET, Key: name }));
      res.type(obj.ContentType || 'application/octet-stream');
      if (obj.ContentLength) res.set('Content-Length', String(obj.ContentLength));
      obj.Body.pipe(res);
      return true;
    } catch (e) {
      if (e.name === 'NoSuchKey') return false;
      throw e;
    }
  }
  if (!safeLocal(name)) return false;
  const p = path.join(config.uploadDir, name);
  if (!fs.existsSync(p)) return false;
  res.sendFile(p);
  return true;
}

/** Result of the Lambda file check for an S3 proof: 'ok' | 'bad' | 'pending' | null (not in S3). */
export async function proofCheck(name) {
  if (!isS3Key(name) || !s3) return null;
  try {
    const out = await s3.send(new GetObjectTaggingCommand({ Bucket: BUCKET, Key: name }));
    const tag = out.TagSet.find((t) => t.Key === 'check');
    return tag ? tag.Value : 'pending';
  } catch {
    return null;
  }
}
