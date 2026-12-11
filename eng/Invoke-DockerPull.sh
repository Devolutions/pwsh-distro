#!/bin/sh
set -eu

if [ "$#" -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: Invoke-DockerPull.sh <image>" >&2
  exit 2
fi

# Registry token endpoints occasionally time out on hosted runners; retry before docker run pulls implicitly.
image="$1"
max_attempts=5
delay=10
attempt=1

while ! docker pull --quiet "$image"; do
  if [ "$attempt" -ge "$max_attempts" ]; then
    echo "Failed to pull $image after $attempt attempts." >&2
    exit 1
  fi
  echo "Pulling $image failed (attempt $attempt of $max_attempts); retrying in ${delay}s." >&2
  sleep "$delay"
  attempt=$((attempt + 1))
  delay=$((delay * 2))
done
