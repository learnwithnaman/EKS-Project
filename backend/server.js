const express = require('express');
const mongoose = require('mongoose');
const cors = require('cors');
require('dotenv').config();

const app = express();

const PORT = process.env.PORT || 5000;
const HOST = '0.0.0.0'; // must bind to all interfaces inside a container/pod
const MONGO_URI = process.env.MONGO_URI;

if (!MONGO_URI) {
  console.error('❌ MONGO_URI is not set. Set it via ConfigMap/Secret/.env before starting.');
  process.exit(1);
}

// ---------------------------------------------------------------------------
// CORS
// ---------------------------------------------------------------------------
// ALLOWED_ORIGINS is a comma-separated list of origins, e.g.:
//   ALLOWED_ORIGINS=http://localhost:3000,https://shop.example.com
// If unset, falls back to permissive localhost origins for local development.
// In the EKS deployment the browser talks to the backend through the same
// ALB origin as the frontend (path-based routing), so CORS generally never
// triggers there — but this stays configurable rather than hardcoded to a
// specific IP/host, which would silently break the moment that IP changes.
const allowedOrigins = (process.env.ALLOWED_ORIGINS || 'http://localhost:3000')
  .split(',')
  .map(o => o.trim())
  .filter(Boolean);

app.use(cors({
  origin(origin, callback) {
    // Allow non-browser tools (curl, health checks) which send no Origin header.
    if (!origin || allowedOrigins.includes(origin)) return callback(null, true);
    callback(new Error(`CORS: origin ${origin} not allowed`));
  },
  credentials: true,
  methods: ['GET', 'POST', 'PUT', 'DELETE', 'OPTIONS'],
  allowedHeaders: ['Content-Type', 'Authorization'],
}));

app.use(express.json());

// ---------------------------------------------------------------------------
// Routes
// ---------------------------------------------------------------------------
app.use('/api/auth', require('./routes/auth'));
app.use('/api/products', require('./routes/products'));
app.use('/api/orders', require('./routes/orders'));
app.use('/api/cart', require('./routes/cart'));

// Liveness/readiness probes hit this. Keep it dependency-free/fast.
app.get('/api/health', (req, res) => {
  const dbState = mongoose.connection.readyState; // 1 = connected
  res.status(dbState === 1 ? 200 : 503).json({
    status: dbState === 1 ? 'OK' : 'DB_DISCONNECTED',
    message: 'ShopSphere API running',
  });
});

// Fallback 404 for unknown API routes
app.use('/api', (req, res) => res.status(404).json({ message: 'Not found' }));

// Centralized error handler (covers CORS rejection above and any thrown errors)
app.use((err, req, res, next) => {
  console.error('❌ Unhandled error:', err.message);
  res.status(err.status || 500).json({ message: err.message || 'Server error' });
});

// ---------------------------------------------------------------------------
// Startup: connect to MongoDB, then start listening. Retries on failure
// instead of crashing immediately — useful during rolling restarts / while
// the mongodb pod is still coming up, so Kubernetes doesn't get stuck in a
// tight CrashLoopBackOff before Mongo is even reachable.
// ---------------------------------------------------------------------------
async function connectWithRetry(retries = 10, delayMs = 5000) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      await mongoose.connect(MONGO_URI, { serverSelectionTimeoutMS: 5000 });
      console.log('✅ MongoDB Connected');
      return;
    } catch (err) {
      console.error(`❌ DB connection attempt ${attempt}/${retries} failed: ${err.message}`);
      if (attempt === retries) throw err;
      await new Promise(r => setTimeout(r, delayMs));
    }
  }
}

let server;

connectWithRetry()
  .then(() => {
    server = app.listen(PORT, HOST, () =>
      console.log(`🚀 Server running on http://${HOST}:${PORT}`)
    );
  })
  .catch(err => {
    console.error('❌ Could not connect to MongoDB, exiting:', err.message);
    process.exit(1);
  });

// Graceful shutdown so Kubernetes rolling updates / pod termination don't
// drop in-flight requests.
function shutdown(signal) {
  console.log(`\n${signal} received: shutting down gracefully...`);
  if (server) {
    server.close(() => {
      mongoose.connection.close(false, () => {
        console.log('✅ HTTP server and MongoDB connection closed');
        process.exit(0);
      });
    });
    // Force-exit if close hangs
    setTimeout(() => process.exit(1), 10000).unref();
  } else {
    process.exit(0);
  }
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
