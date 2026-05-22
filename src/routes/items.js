const express = require('express');
const { v4: uuidv4 } = require('uuid');
const { dbGet, dbAll, dbRun } = require('../db/database');
const { ValidationError, NotFoundError } = require('../middleware/errorHandler');

const router = express.Router();

const VALID_STATUSES = ['active', 'inactive'];

function validateItem(body, requireName = true) {
  const errors = [];
  if (requireName && (body.name === undefined || body.name === null)) {
    errors.push('name is required');
  }
  if (body.name !== undefined && typeof body.name !== 'string') {
    errors.push('name must be a string');
  }
  if (body.name !== undefined && typeof body.name === 'string' && body.name.trim().length === 0) {
    errors.push('name cannot be empty');
  }
  if (body.description !== undefined && body.description !== null && typeof body.description !== 'string') {
    errors.push('description must be a string');
  }
  if (body.status !== undefined && !VALID_STATUSES.includes(body.status)) {
    errors.push(`status must be one of: ${VALID_STATUSES.join(', ')}`);
  }
  if (errors.length) throw new ValidationError(errors.join('; '));
}

// GET /api/items — list with pagination, search, status filter
router.get('/', async (req, res, next) => {
  try {
    const page = Math.max(1, parseInt(req.query.page) || 1);
    const limit = Math.min(100, Math.max(1, parseInt(req.query.limit) || 20));
    const offset = (page - 1) * limit;
    const search = req.query.q ? `%${req.query.q}%` : null;
    const { status } = req.query;

    if (status && !VALID_STATUSES.includes(status)) {
      throw new ValidationError(`status filter must be one of: ${VALID_STATUSES.join(', ')}`);
    }

    const where = [];
    const params = [];

    if (search) {
      where.push('(name LIKE ? OR description LIKE ?)');
      params.push(search, search);
    }
    if (status) {
      where.push('status = ?');
      params.push(status);
    }

    const whereClause = where.length ? `WHERE ${where.join(' AND ')}` : '';

    const countRow = await dbGet(`SELECT COUNT(*) AS total FROM items ${whereClause}`, params);
    const items = await dbAll(
      `SELECT * FROM items ${whereClause} ORDER BY created_at DESC LIMIT ? OFFSET ?`,
      [...params, limit, offset]
    );

    res.json({
      data: items,
      pagination: {
        page,
        limit,
        total: countRow.total,
        pages: Math.ceil(countRow.total / limit),
      },
    });
  } catch (err) {
    next(err);
  }
});

// GET /api/items/:id
router.get('/:id', async (req, res, next) => {
  try {
    const item = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    if (!item) throw new NotFoundError(`Item '${req.params.id}' not found`);
    res.json(item);
  } catch (err) {
    next(err);
  }
});

// POST /api/items
router.post('/', async (req, res, next) => {
  try {
    validateItem(req.body);
    const { name, description = null, status = 'active' } = req.body;
    const id = uuidv4();
    const now = new Date().toISOString();
    await dbRun(
      'INSERT INTO items (id, name, description, status, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)',
      [id, name.trim(), description, status, now, now]
    );
    const item = await dbGet('SELECT * FROM items WHERE id = ?', [id]);
    res.status(201).json(item);
  } catch (err) {
    next(err);
  }
});

// PUT /api/items/:id — full replacement
router.put('/:id', async (req, res, next) => {
  try {
    const item = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    if (!item) throw new NotFoundError(`Item '${req.params.id}' not found`);
    validateItem(req.body);
    const { name, description = null, status = 'active' } = req.body;
    const now = new Date().toISOString();
    await dbRun(
      'UPDATE items SET name = ?, description = ?, status = ?, updated_at = ? WHERE id = ?',
      [name.trim(), description, status, now, req.params.id]
    );
    const updated = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    res.json(updated);
  } catch (err) {
    next(err);
  }
});

// PATCH /api/items/:id — partial update
router.patch('/:id', async (req, res, next) => {
  try {
    const item = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    if (!item) throw new NotFoundError(`Item '${req.params.id}' not found`);
    validateItem(req.body, false);

    const fields = [];
    const params = [];

    if (req.body.name !== undefined) {
      fields.push('name = ?');
      params.push(req.body.name.trim());
    }
    if (req.body.description !== undefined) {
      fields.push('description = ?');
      params.push(req.body.description);
    }
    if (req.body.status !== undefined) {
      fields.push('status = ?');
      params.push(req.body.status);
    }

    if (fields.length === 0) return res.json(item);

    fields.push('updated_at = ?');
    params.push(new Date().toISOString(), req.params.id);

    await dbRun(`UPDATE items SET ${fields.join(', ')} WHERE id = ?`, params);
    const updated = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    res.json(updated);
  } catch (err) {
    next(err);
  }
});

// DELETE /api/items/:id
router.delete('/:id', async (req, res, next) => {
  try {
    const item = await dbGet('SELECT * FROM items WHERE id = ?', [req.params.id]);
    if (!item) throw new NotFoundError(`Item '${req.params.id}' not found`);
    await dbRun('DELETE FROM items WHERE id = ?', [req.params.id]);
    res.status(204).end();
  } catch (err) {
    next(err);
  }
});

module.exports = router;
