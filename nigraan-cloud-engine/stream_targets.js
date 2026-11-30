function getStreamTargets() {
  const targets = [
    {
      name: 'facebook',
      url: process.env.FACEBOOK_RTMPS_URL
    },
    {
      name: 'youtube',
      url: process.env.YOUTUBE_RTMPS_URL
    }
  ];

  const configured = targets.filter(
    target => target.url && target.url.trim()
  );

  if (configured.length !== 2) {
    throw new Error(
      'Both Facebook and YouTube RTMPS URLs must be configured.'
    );
  }

  for (const target of configured) {
    let parsed;

    try {
      parsed = new URL(target.url);
    } catch {
      throw new Error(
        `Invalid ${target.name} streaming URL.`
      );
    }

    if (
      parsed.protocol !== 'rtmps:' ||
      !parsed.hostname ||
      parsed.username ||
      parsed.password ||
      parsed.hash
    ) {
      throw new Error(
        `${target.name} must use a valid RTMPS publish URL.`
      );
    }
  }

  return configured;
}

// Escape characters that have special meaning in FFmpeg tee syntax.
function escapeTeeTarget(value) {
  const special = new Set([
    '\\',
    '|',
    "'",
    '[',
    ']'
  ]);

  return [...value]
    .map(char => special.has(char) ? `\\${char}` : char)
    .join('');
}

function buildTeeOutput(targets) {
  return targets.map(target => {
    const safeUrl = escapeTeeTarget(target.url);

    return (
      `[f=flv:use_fifo=1:onfail=ignore]${safeUrl}`
    );
  }).join('|');
}

module.exports = {
  getStreamTargets,
  buildTeeOutput
};
