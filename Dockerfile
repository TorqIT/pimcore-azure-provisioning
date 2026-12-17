FROM docker:29.10.2-cli@sha256:cc8dfc3346c62e18fef4a763004e6a4a09edbe23c2796b5a531bc416fea27439 AS docker-cli

FROM mcr.microsoft.com/azure-cli@sha256:cf40cc2f8895161698cfb16aec989c60250e66c105b57752b30a20d87d515963

# Install required packages
RUN tdnf update -y; \
	tdnf upgrade -y; \
    tdnf install -y curl tar jq vim openssh-clients; \
    PYTHONPATH=/usr/lib/az/lib/python3.12/site-packages \
        python3.12 -m pip install --upgrade --prefix /usr/lib/az \
        "PyJWT>=2.13.0" "cryptography>=50.0.0" "semver>=3.1.3"; \
    PYTHONPATH=/usr/lib/az/lib/python3.12/site-packages \
        python3.12 -m pip install --upgrade --prefix /usr \
        "msgpack>=1.2.1" "setuptools>=78.1.1"

# Install the Docker CLI from the digest-pinned official image
COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
ENV DOCKER_API_VERSION=1.52

# Configure Azure CLI
RUN az config set bicep.use_binary_from_path=False

# Add Bicep templates and scripts
RUN mkdir -p /azure
ADD /*.sh /azure
ADD /bicep /azure/bicep
ADD /helper-scripts /azure/helper-scripts
ADD /provisioning-scripts /azure/provisioning-scripts

WORKDIR /azure

CMD [ "tail", "-f", "/dev/null" ]
