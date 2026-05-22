class ValidationError extends Error {
  constructor(message) {
    super(message);
    this.name = 'ValidationError';
    this.type = 'validation';
    this.statusCode = 400;
  }
}

class NotFoundError extends Error {
  constructor(message) {
    super(message);
    this.name = 'NotFoundError';
    this.type = 'not_found';
    this.statusCode = 404;
  }
}

function notFound(req, res, next) {
  next(new NotFoundError(`Route ${req.method} ${req.path} not found`));
}

function errorHandler(err, req, res, next) {
  const status = err.statusCode || 500;
  const type = err.type || 'internal_error';
  res.status(status).json({
    error: {
      type,
      message: err.message || 'An unexpected error occurred',
    },
  });
}

module.exports = { ValidationError, NotFoundError, notFound, errorHandler };
