// Reference configuration for Cloudflare Workers deployment of nexora-telemetry.
// Secret binding (never committed): STATS_API_TOKEN
export default {
  name: "nexora-telemetry",
  main: "./src/index.mjs",
  compatibilityDate: "2026-12-19",
  observability: {
    enabled: true,
    logs: {
      enabled: true,
      invocationLogs: true,
      headSamplingRate: 1,
    },
    traces: {
      enabled: true,
      headSamplingRate: 0.1,
    },
  },
  d1Databases: [
    {
      binding: "DB",
      databaseName: "nexora-telemetry",
      databaseId: "feb017ce-740f-4e95-b847-314eb775a3bd",
    },
  ],
  triggers: {
    crons: ["0 4 * * *"],
  },
};
