#!/usr/bin/env groovy

/*
 * Copyright (c) 2026 Status Research & Development GmbH
 * Licensed and distributed under either of
 *   * MIT license (license terms in the root directory or at https://opensource.org/licenses/MIT).
 *   * Apache v2 license (license terms in the root directory or at https://www.apache.org/licenses/LICENSE-2.0).
 * at your option. This file may not be copied, modified, or distributed except according to those terms.
 */

library 'status-jenkins-lib@v1.10.5'

def failedStages = []

pipeline {
  agent {
    dockerfile {
      label 'linuxcontainer'
      filename 'docker/Dockerfile.hive'
      args '--volume=/var/run/docker.sock:/var/run/docker.sock ' +
           '--volume=/nix:/nix ' +
           '--volume=/etc/nix:/etc/nix ' +
           '--user=root '
    }
  }

  parameters {
    string(
      name: 'SIMULATION_NAME',
      defaultValue: 'ethereum/sync',
      description: 'The name of the simulation to run'
    )
    string(
      name: 'PARALLELISM',
      defaultValue: '40',
      description: 'Number of parallel processes to run'
    )
    booleanParam(
      name: 'DOCKER_BUILDOUTPUT',
      defaultValue: true,
      description: 'Whether to output Docker build logs'
    )
  }

  /* Hack fix for params not being set on first run */
  environment {
    SIMULATION_NAME    = "${params.SIMULATION_NAME    ?: 'ethereum/sync'}"
    PARALLELISM        = "${params.PARALLELISM        ?: '40'}"
    DOCKER_BUILDOUTPUT = "${params.DOCKER_BUILDOUTPUT ?: true}"
    PATH               = "/nix/var/nix/profiles/default/bin:${env.PATH}"
    NIX_REMOTE         = 'daemon'
  }

  options {
    disableConcurrentBuilds()
    disableRestartFromStage()
    timestamps()
    ansiColor('xterm')
    timeout(time: 1, unit: 'HOURS')
    buildDiscarder(logRotator(
      numToKeepStr: '5',
      daysToKeepStr: '30',
      artifactNumToKeepStr: '3',
    ))
  }

  stages {
    stage('Build nimbus-eth1') {
      steps {
        sh 'docker build -t statusim/nimbus-eth1:master -f "${WORKSPACE}/Dockerfile" "${WORKSPACE}"'
      }
    }
    stage('Prepare Hive') {
      steps {
        sh """
          git clone --depth 1 https://github.com/ethereum/hive.git ${WORKSPACE}/hive
          cd ${WORKSPACE}/hive
          go build -o hive .
        """
      }
    }
    stage('Build hiveproxy') {
      steps {
        sh 'docker build -t hive/hiveproxy:latest ${WORKSPACE}/hive/hiveproxy'
      }
    }
    stage('Run Hive Tests') {
      parallel {
        stage('sync reth-nimbus') {
          steps {
            script {
              try {
                dir('hive') {
                  sh """
                    ./hive \
                    --sim "${env.SIMULATION_NAME}" \
                    --client-file="${WORKSPACE}/ci/reth-nimbus-sync-config.yml" \
                    --sim.parallelism=${env.PARALLELISM} \
                    --sim.loglevel 4 \
                    --sim.limit "^sync\$" \
                    --docker.nocache hive/clients/nimbus-el \
                    ${env.DOCKER_BUILDOUTPUT == 'true' ? '--docker.buildoutput' : ''}
                  """
                }
              } catch (e) {
                failedStages << env.STAGE_NAME
                throw e
              }
            }
          }
        }
        stage('sync geth-nimbus') {
          steps {
            script {
              try {
                dir('hive') {
                  sh """
                    ./hive \
                    --sim "${env.SIMULATION_NAME}" \
                    --client-file="${WORKSPACE}/ci/geth-nimbus-sync-config.yml" \
                    --sim.parallelism=${env.PARALLELISM} \
                    --sim.loglevel 4 \
                    --sim.limit "^sync\$" \
                    --docker.nocache hive/clients/nimbus-el \
                    ${env.DOCKER_BUILDOUTPUT == 'true' ? '--docker.buildoutput' : ''}
                  """
                }
              } catch (e) {
                failedStages << env.STAGE_NAME
                throw e
              }
            }
          }
        }
      }
    }
  }

  post {
    success {
      script {
        if (utils.isPRBuild()) { github.notifyPR(true, uploadLog: true) }
      }
    }
    failure {
      script {
        if (utils.isPRBuild()) { github.notifyPR(false, uploadLog: true) }
        if (!env.CHANGE_ID) { return }
        withCredentials([string(credentialsId: 'discord-hive-webhook', variable: 'DISCORD_WEBHOOK_URL')]) {
          withEnv([
            "FAILED_STAGES=${failedStages.join(', ') ?: 'unknown'}",
            "SIMULATION_NAME=${env.SIMULATION_NAME}"
          ]) {
            sh './scripts/hive-notify-discord.sh'
          }
        }
      }
    }
    always {
      archiveArtifacts artifacts: 'hive/workspace/logs/**', allowEmptyArchive: true
      catchError(buildResult: null, stageResult: 'UNSTABLE', message: 'Hive log upload failed') {
        withCredentials([sshUserPrivateKey(credentialsId: 'hive-logs-upload-ssh', keyFileVariable: 'HIVE_SSH_KEY')]) {
          sh './scripts/hive-upload-logs.sh'
        }
      }
    }
    cleanup {
      sh './scripts/hive-cleanup.sh'
      sh 'rm -rf ${WORKSPACE}/hive'
    }
  }
}
