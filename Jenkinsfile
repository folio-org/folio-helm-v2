#!groovy

import org.folio.Constants
import org.folio.jenkins.PodTemplates
import org.folio.utilities.Logger
import org.jenkinsci.plugins.workflow.libs.Library

@Library('pipelines-shared-library') _

final String PRODUCTION_REPOSITORY = 'folio-helm-v2'
final String PRODUCTION_BRANCH = 'master'

properties([
  buildDiscarder(logRotator(numToKeepStr: '30')),
  disableConcurrentBuilds(),
  parameters([
    string(name: 'HELM_BRANCH', defaultValue: PRODUCTION_BRANCH, trim: true,
      description: "Branch of folio-helm-v2 to package the charts from. ${PRODUCTION_REPOSITORY} accepts charts from ${PRODUCTION_BRANCH} only"),
    choice(name: 'HELM_NEXUS_REPOSITORY', choices: [PRODUCTION_REPOSITORY, 'folio-helm-v2-test'],
      description: 'Nexus Helm repository to publish to'),
    booleanParam(name: 'INDEX_ALL', defaultValue: false,
      description: 'Publish every chart instead of the charts changed by the last commit'),
    string(name: 'CHARTS', defaultValue: '', trim: true,
      description: 'Publish only these charts: names separated by spaces or commas. Empty: the charts changed by the last commit'),
    booleanParam(name: 'DRY_RUN', defaultValue: false,
      description: 'Package the charts without uploading them'),
    folioParameters.refreshParameters()
  ])
])

if (params.REFRESH_PARAMETERS) {
  currentBuild.result = 'ABORTED'
  return
}

String branch = params.HELM_BRANCH ?: PRODUCTION_BRANCH
String repository = params.HELM_NEXUS_REPOSITORY ?: PRODUCTION_REPOSITORY
boolean indexAll = params.INDEX_ALL ?: false
boolean dryRun = params.DRY_RUN ?: false

if (!(branch ==~ /[A-Za-z0-9._\/-]+/) || branch.contains('..') || branch.startsWith('-')) {
  error("Invalid HELM_BRANCH '${branch}'")
}

List<String> charts = []
for (String chart : (params.CHARTS ?: '').split(/[\s,]+/)) {
  if (!chart) {
    continue
  }
  if (!(chart ==~ /[a-z0-9][a-z0-9-]*/)) {
    error("Invalid chart name '${chart}' in CHARTS")
  }
  charts.add(chart)
}

if (indexAll && charts) {
  error('INDEX_ALL and CHARTS are mutually exclusive')
}
if (repository == PRODUCTION_REPOSITORY && branch != PRODUCTION_BRANCH) {
  error("${PRODUCTION_REPOSITORY} accepts charts from ${PRODUCTION_BRANCH} only; publish ${branch} to folio-helm-v2-test")
}

List<String> arguments = ['--yes', '--repository', repository]
if (indexAll) {
  arguments.add('--all')
}
for (String chart : charts) {
  arguments.addAll(['--chart', chart])
}
if (dryRun) {
  arguments.add('--dry-run')
}
String mode = indexAll ? 'all charts' : (charts ? charts.join(', ') : 'changed by the last commit')

PodTemplates podTemplates = new PodTemplates(this)
Logger logger = new Logger(this, env.JOB_BASE_NAME)

ansiColor('xterm') {
  podTemplates.rancherAgent {
    try {
      stage('Ini') {
        buildName("${repository}.${env.BUILD_ID}")
        buildDescription("${branch}: ${mode}${dryRun ? ' (dry run)' : ''}")
      }

      stage('Checkout') {
        checkout scmGit(
          branches: [[name: "refs/heads/${branch}"]],
          userRemoteConfigs: [[url: "${Constants.FOLIO_GITHUB_URL}/folio-helm-v2.git"]]
        )
      }

      stage('Package and publish') {
        withEnv(["INDEX_CHARTS_ARGS=${arguments.join(' ')}"]) {
          withCredentials([usernamePassword(credentialsId: Constants.NEXUS_PUBLISH_CREDENTIALS_ID,
            usernameVariable: 'NEXUS_USERNAME', passwordVariable: 'NEXUS_PASSWORD')]) {
            sh 'bash scripts/index-charts.sh $INDEX_CHARTS_ARGS'
          }
        }
      }
    } catch (e) {
      logger.warning("Caught exception: ${e}")
      error(e.getMessage())
    } finally {
      stage('Cleanup') {
        cleanWs notFailBuild: true
      }
    }
  }
}
