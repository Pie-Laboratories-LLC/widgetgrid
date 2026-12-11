import { Stack, CfnOutput, Duration, RemovalPolicy } from 'aws-cdk-lib';
import * as s3 from 'aws-cdk-lib/aws-s3';
import * as cloudfront from 'aws-cdk-lib/aws-cloudfront';
import * as origins from 'aws-cdk-lib/aws-cloudfront-origins';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as elbv2 from 'aws-cdk-lib/aws-elasticloadbalancingv2';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as route53Targets from 'aws-cdk-lib/aws-route53-targets';
import { Certificate, CertificateValidation } from 'aws-cdk-lib/aws-certificatemanager';
import { ENVOY_GATEWAY_NODE_PORT } from './eks-stack.js';

const PROD_HOST = 'www.pie-laboratories.com';
const APEX_HOST = 'pie-laboratories.com';
// What the CDN serves from S3 instead of the cluster: The Last Naming's
// models, fonts and icons (packages/if/dist/assets in ~/GIT/the-last-naming,
// synced by infra/eks/deploy.sh) -- at the same path the static server used
// to serve them from, so the game itself doesn't change.
export const GAME_ASSETS_PATH = 'widgets/the-last-naming-vendor/assets';

// The public sibling of DevGatewayStack -- same VPC/ALB/NodePort-egress
// shape, but no Cognito/SAML wall at all: this is the environment meant to
// be reachable by anyone, not gated behind SSO the way dev deliberately
// is. A new file rather than a parameterized DevGatewayStack, same
// reasoning as prod-eks-stack.js/prod-rds-stack.js -- that stack is live,
// working, and not worth risking for a structurally different (no-auth)
// listener.
//
// Owns its own Certificate (rather than DnsStack growing a second one) so
// DnsStack -- and dev's already-issued cert -- stays completely untouched
// by this work.
export class ProdGatewayStack extends Stack {
  constructor(scope, id, props) {
    super(scope, id, props);
    const { hostedZone } = props;

    // Own VPC, not shared with dev -- see the deploy plan's isolation
    // decision. Same cost-minimized tier as dev's (2 AZ, 1 NAT gateway).
    const vpc = new ec2.Vpc(this, 'Vpc', {
      maxAzs: 2,
      natGateways: 1,
      subnetConfiguration: [
        { name: 'public', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24 },
        { name: 'private', subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS, cidrMask: 24 },
      ],
    });
    this.vpc = vpc;

    const alb = new elbv2.ApplicationLoadBalancer(this, 'Alb', {
      vpc,
      internetFacing: true,
    });
    this.albSecurityGroup = alb.connections.securityGroups[0];

    // Same egress-rule gap as DevGatewayStack's identical comment explains
    // -- a target group referenced by ARN (not a local construct) doesn't
    // get its matching egress side added automatically.
    this.albSecurityGroup.addEgressRule(
      ec2.Peer.ipv4(vpc.vpcCidrBlock),
      ec2.Port.tcp(ENVOY_GATEWAY_NODE_PORT),
      'ALB to envoy-gateway NodePort on any node in the VPC',
    );

    alb.addRedirect({
      sourceProtocol: elbv2.ApplicationProtocol.HTTP,
      sourcePort: 80,
      targetProtocol: elbv2.ApplicationProtocol.HTTPS,
      targetPort: 443,
    });

    // APEX_HOST as a SAN, not a second Certificate -- one cert covers both
    // names this ALB terminates TLS for. (CloudFront uses it too, below:
    // it's in us-east-1, as CloudFront requires.)
    const certificate = new Certificate(this, 'ProdCertificate', {
      domainName: PROD_HOST,
      subjectAlternativeNames: [APEX_HOST],
      validation: CertificateValidation.fromDns(hostedZone),
    });

    // THE CDN (2026-12-10): CloudFront in front of the whole site, so the
    // game's assets come from S3, cached at the edge, instead of from the
    // static-server pods (max-age=0, every player's every model through two
    // t4g nodes) -- and a changed model is an `aws s3 sync`, not an image
    // rebuild.
    //
    // Everything else goes on to this ALB exactly as before: uncached, every
    // header, cookie and query string passed (ALL_VIEWER). The Host header
    // passed is www's (or the apex's, which the ALB still redirects), so
    // CloudFront's TLS to the ALB is checked against that name -- the
    // certificate above covers it; no origin-only hostname needed. 60 s is
    // CloudFront's longest wait between bytes without a quota raise: a quiet
    // stream (WatchSiteConfig, the chat and blog subscriptions) is cut then,
    // and reconnects 2 s later as every one of them already does.
    const gameAssets = new s3.Bucket(this, 'GameAssets', {
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      encryption: s3.BucketEncryption.S3_MANAGED,
      enforceSSL: true,
      removalPolicy: RemovalPolicy.RETAIN,
    });
    this.gameAssets = gameAssets;
    const site = new origins.HttpOrigin(alb.loadBalancerDnsName, {
      protocolPolicy: cloudfront.OriginProtocolPolicy.HTTPS_ONLY,
      readTimeout: Duration.seconds(60),
    });
    const distribution = new cloudfront.Distribution(this, 'Cdn', {
      comment: 'pie-laboratories.com: the site (ALB), and The Last Naming\'s assets (S3)',
      domainNames: [PROD_HOST, APEX_HOST],
      certificate,
      priceClass: cloudfront.PriceClass.PRICE_CLASS_100,
      defaultBehavior: {
        origin: site,
        viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
        allowedMethods: cloudfront.AllowedMethods.ALLOW_ALL,
        cachePolicy: cloudfront.CachePolicy.CACHING_DISABLED,
        originRequestPolicy: cloudfront.OriginRequestPolicy.ALL_VIEWER,
        compress: false,
      },
      additionalBehaviors: {
        [`/${GAME_ASSETS_PATH}/*`]: {
          origin: origins.S3BucketOrigin.withOriginAccessControl(gameAssets),
          viewerProtocolPolicy: cloudfront.ViewerProtocolPolicy.REDIRECT_TO_HTTPS,
          allowedMethods: cloudfront.AllowedMethods.ALLOW_GET_HEAD,
          cachePolicy: cloudfront.CachePolicy.CACHING_OPTIMIZED,
          compress: true,
        },
      },
    });

    // Where www and the apex point: the ALB, until `-c prodCdn=true` -- then
    // CloudFront. Two phases, so the distribution can be tried (curl
    // --resolve) before anyone's sent to it; and back is the same flag.
    const viaCdn = this.node.tryGetContext('prodCdn') === 'true' || this.node.tryGetContext('prodCdn') === true;
    const front = () => route53.RecordTarget.fromAlias(viaCdn
      ? new route53Targets.CloudFrontTarget(distribution)
      : new route53Targets.LoadBalancerTarget(alb));

    new route53.ARecord(this, 'ProdAliasRecord', {
      zone: hostedZone,
      recordName: 'www',
      target: front(),
    });

    // Apex (pie-laboratories.com, no subdomain) aliases the same front --
    // it never reaches the app itself, only exists so the redirect rule
    // below has something to answer on. recordName omitted, not 'www' or
    // '', to alias the zone's own root.
    new route53.ARecord(this, 'ApexAliasRecord', {
      zone: hostedZone,
      target: front(),
    });

    new CfnOutput(this, 'CdnDomain', { value: distribution.distributionDomainName });
    new CfnOutput(this, 'CdnDistributionId', { value: distribution.distributionId });
    new CfnOutput(this, 'GameAssetsBucket', { value: gameAssets.bucketName });

    // Set via `-c prodEnvoyTargetGroupArn=<arn>` on this stack's next
    // deploy, AFTER WidgetgridProdEksStack has deployed and printed its
    // EnvoyTargetGroupArn output -- same one-directional hand-off as dev's
    // `envoyTargetGroupArn` context key (see dev-gateway-stack.js's
    // identical comment), under its own key so the two environments' CDK
    // context values can never collide.
    const envoyTargetGroupArn = this.node.tryGetContext('prodEnvoyTargetGroupArn');
    const next = envoyTargetGroupArn
      ? elbv2.ListenerAction.forward([
          elbv2.ApplicationTargetGroup.fromTargetGroupAttributes(this, 'EnvoyTargetGroup', {
            targetGroupArn: envoyTargetGroupArn,
          }),
        ])
      : elbv2.ListenerAction.fixedResponse(200, {
          contentType: 'text/plain',
          messageBody: 'widgetgrid prod -- nothing deployed here yet',
        });

    // No AuthenticateCognitoAction wrapper -- this is the whole point of
    // this stack existing separately from DevGatewayStack: public,
    // unauthenticated at the gateway. The app's own owner-login flow
    // (SMS code, see packages/server/src/services/authService.js) is
    // still the only gate on any administrative action, same as it always
    // was underneath dev's SSO wall.
    const httpsListener = alb.addListener('HttpsListener', {
      port: 443,
      certificates: [certificate],
      defaultAction: next,
    });

    // Apex requests never reach the target group -- a real ALB-level 301
    // to the www host, no compute involved, evaluated before the listener's
    // default (forward) action since it's a listener rule rather than that
    // default action itself.
    httpsListener.addAction('ApexRedirect', {
      priority: 1,
      conditions: [elbv2.ListenerCondition.hostHeaders([APEX_HOST])],
      action: elbv2.ListenerAction.redirect({
        host: PROD_HOST,
        permanent: true,
      }),
    });

    new CfnOutput(this, 'ProdUrl', { value: `https://${PROD_HOST}` });
  }
}
