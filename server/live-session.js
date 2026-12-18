import { sign } from 'node:crypto';

export function createLiveToken(uid, account = JSON.parse(process.env.FIREBASE_SERVICE_ACCOUNT_JSON), now = Math.floor(Date.now() / 1000)) {
  if (account.project_id !== 'sim-bridge-28704' || !uid) throw new Error('Invalid live session project');
  const encode = value => Buffer.from(JSON.stringify(value)).toString('base64url');
  const unsigned = encode({alg:'RS256',typ:'JWT'}) + '.' + encode({
    iss:account.client_email,sub:account.client_email,
    aud:'https://identitytoolkit.googleapis.com/google.identity.identitytoolkit.v1.IdentityToolkit',
    iat:now,exp:now+3600,uid,
  });
  return unsigned + '.' + sign('RSA-SHA256',Buffer.from(unsigned),account.private_key).toString('base64url');
}
