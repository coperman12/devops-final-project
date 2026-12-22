# Local Jenkins used to develop and test the pipelines.
# It reuses the host Docker daemon (socket mounted at run time), so image
# builds and smoke tests in the pipelines run on the same machine.
FROM jenkins/jenkins:lts-jdk17

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends docker-cli python3 python3-venv python3-pip curl git \
    && rm -rf /var/lib/apt/lists/*

USER jenkins
RUN jenkins-plugin-cli --plugins \
    configuration-as-code \
    job-dsl \
    git \
    workflow-aggregator \
    credentials-binding \
    timestamper \
    junit

ENV JAVA_OPTS="-Djenkins.install.runSetupWizard=false"
COPY casc.yaml /usr/share/jenkins/ref/casc.yaml
ENV CASC_JENKINS_CONFIG=/usr/share/jenkins/ref/casc.yaml
