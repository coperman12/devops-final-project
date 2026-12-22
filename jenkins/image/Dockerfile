# Jenkins image for the project (runs on the Jenkins EC2 server).
# It uses the host Docker daemon (socket mounted at run time), so image
# builds and smoke tests in the pipelines run on the same machine.
FROM jenkins/jenkins:lts-jdk17

USER root
RUN apt-get update \
    && apt-get install -y --no-install-recommends docker-cli python3 python3-venv python3-pip curl git \
    && rm -rf /var/lib/apt/lists/*

# CD tooling: Terraform (official binary) and Ansible.
ARG TERRAFORM_VERSION=1.17.3
RUN apt-get update \
    && apt-get install -y --no-install-recommends unzip openssh-client ansible-core \
    && rm -rf /var/lib/apt/lists/* \
    && curl -fsSL -o /tmp/tf.zip \
        "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_$(dpkg --print-architecture).zip" \
    && unzip -o /tmp/tf.zip terraform -d /usr/local/bin \
    && rm /tmp/tf.zip

USER jenkins
RUN jenkins-plugin-cli --plugins \
    configuration-as-code \
    job-dsl \
    git \
    github \
    workflow-aggregator \
    credentials-binding \
    timestamper \
    junit

ENV JAVA_OPTS="-Djenkins.install.runSetupWizard=false"
COPY casc.yaml /usr/share/jenkins/ref/casc.yaml
ENV CASC_JENKINS_CONFIG=/usr/share/jenkins/ref/casc.yaml
