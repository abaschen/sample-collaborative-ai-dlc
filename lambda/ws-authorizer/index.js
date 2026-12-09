import { CognitoJwtVerifier } from 'aws-jwt-verify';
import { Logger } from '@aws-lambda-powertools/logger';
import { preloadVerifier } from '../shared/preloaded-jwks.js';

const logger = new Logger({ persistentKeys: { component: 'ws-authorizer' } });

let verifier;
const getVerifier = () => {
  if (!verifier) {
    verifier = CognitoJwtVerifier.create({
      userPoolId: process.env.COGNITO_USER_POOL_ID,
      tokenUse: 'id',
      clientId: process.env.COGNITO_CLIENT_ID,
    });
  }
  return verifier;
};

// Private network profile: no route to the public JWKS URL. Load the JWKS the
// deployer published to SSM, and retry at most once a minute until it exists.
const JWKS_RETRY_MS = 60_000;
let jwksLoaded = false;
let jwksNextAttempt = 0;
const ensurePublishedJwks = async () => {
  const name = process.env.COGNITO_JWKS_PARAMETER;
  if (!name || jwksLoaded || Date.now() < jwksNextAttempt) return;
  jwksNextAttempt = Date.now() + JWKS_RETRY_MS;
  try {
    const { SSMClient, GetParameterCommand } = await import('@aws-sdk/client-ssm');
    const { Parameter } = await new SSMClient({}).send(new GetParameterCommand({ Name: name }));
    jwksLoaded = preloadVerifier(getVerifier(), Parameter?.Value);
    if (!jwksLoaded) logger.warn('Cognito JWKS is not published yet', { parameter: name });
  } catch (err) {
    logger.error('Loading the published Cognito JWKS failed', err);
  }
};

export const handler = async (event, context) => {
  if (context) logger.addContext(context);
  const token = event.queryStringParameters?.token;
  const methodArn = event.methodArn;

  if (!token) {
    logger.info('No token provided');
    return generatePolicy('user', 'Deny', methodArn);
  }

  try {
    await ensurePublishedJwks();
    const payload = await getVerifier().verify(token);
    return generatePolicy(payload.sub, 'Allow', methodArn, {
      userId: payload.sub,
      userName: payload['cognito:username'] || payload.email || payload.sub,
    });
  } catch (err) {
    logger.error('Token verification failed', err);
    return generatePolicy('user', 'Deny', methodArn);
  }
};

const generatePolicy = (principalId, effect, resource, context = {}) => ({
  principalId,
  policyDocument: {
    Version: '2012-10-17',
    Statement: [{ Action: 'execute-api:Invoke', Effect: effect, Resource: resource }],
  },
  context,
});
