# Fake Kasa device emulator image (demo and e2e stacks). Standard library only, no packages.
# Built from the REPO ROOT (`make harness-build`): it takes the fleet's healthcheck probe and
# logging module from where the collector keeps them. harness/Dockerfile.dockerignore admits
# exactly the files copied here.
FROM python:3.14-slim
WORKDIR /app
COPY harness/fake_kasa.py harness/fake_smart.py harness/liveness.py /app/harness/
COPY app/core/logging_config.py /app/app/core/logging_config.py
COPY scripts/healthcheck.py /app/scripts/healthcheck.py
# IOT protocol port (UDP + TCP); SMART discovery (UDP 20002) and KLAP over HTTP (80).
# Internal only in the e2e stack.
EXPOSE 9999/udp 9999/tcp 20002/udp 80/tcp
HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["python", "-I", "-S", "/app/scripts/healthcheck.py", "alive", "/tmp/alive", "30"]
# The IOT emulator by default; a SMART strip runs `python3 -m harness.fake_smart`.
CMD ["python3", "-m", "harness.fake_kasa"]
