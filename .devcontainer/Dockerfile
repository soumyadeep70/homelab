FROM debian:trixie-slim

ARG USERNAME=noob
ARG USER_UID=1000
ARG USER_GID=1000

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
  sudo \
  procps \
  nano \
  git \
  curl \
  make \
  xz-utils \
  ca-certificates \
  && rm -rf /var/lib/apt/lists/*

RUN curl --proto '=https' --tlsv1.2 -L https://nixos.org/nix/install \
  | sh -s -- --daemon

RUN mkdir -p /etc/nix && \
  printf '%s\n' \
  'experimental-features = nix-command flakes' \
  'sandbox = false' \
  >> /etc/nix/nix.conf

RUN groupadd --gid ${USER_GID} ${USERNAME} \
  && useradd \
  --uid ${USER_UID} \
  --gid ${USER_GID} \
  --create-home \
  --shell /bin/bash \
  ${USERNAME}

RUN echo "${USERNAME} ALL=(ALL) NOPASSWD:ALL" \
  > /etc/sudoers.d/${USERNAME} \
  && chmod 0440 /etc/sudoers.d/${USERNAME}

COPY nix-entrypoint.sh /usr/local/bin/nix-entrypoint.sh
RUN chmod +x /usr/local/bin/nix-entrypoint.sh
ENV NIX_REMOTE=daemon
ENTRYPOINT ["/usr/local/bin/nix-entrypoint.sh"]
CMD ["sleep", "infinity"]

USER ${USERNAME}
ENV HOME=/home/${USERNAME}
ENV PATH="${HOME}/.local/bin:${PATH}"
ENV EDITOR="nano"
WORKDIR /workspaces
