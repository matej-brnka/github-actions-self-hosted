// A page, an API and a database: just enough to show a full E2E setup.
import http from 'node:http';
import pg from 'pg';

const db = new pg.Pool({ connectionString: process.env.DATABASE_URL });
await db.query('CREATE TABLE IF NOT EXISTS notes (id serial PRIMARY KEY, text text NOT NULL)');

const page = `<!doctype html><title>Notes</title>
<h1>Notes</h1>
<form><label>Note <input name="text" required></label> <button>Add</button></form>
<ul></ul>
<script>
  const list = document.querySelector('ul');
  async function load() {
    const notes = await (await fetch('/api/notes')).json();
    list.replaceChildren(...notes.map((n) => Object.assign(document.createElement('li'), { textContent: n.text })));
  }
  document.querySelector('form').addEventListener('submit', async (event) => {
    event.preventDefault();
    await fetch('/api/notes', { method: 'POST', body: new FormData(event.target).get('text') });
    event.target.reset();
    await load();
  });
  load();
</script>`;

http.createServer(async (request, response) => {
  try {
    if (request.url === '/health') {
      await db.query('SELECT 1');
      response.end('ok');
    } else if (request.url === '/api/notes' && request.method === 'POST') {
      let text = '';
      for await (const chunk of request) text += chunk;
      await db.query('INSERT INTO notes (text) VALUES ($1)', [text]);
      response.writeHead(201).end();
    } else if (request.url === '/api/notes') {
      const { rows } = await db.query('SELECT id, text FROM notes ORDER BY id');
      response.setHeader('content-type', 'application/json').end(JSON.stringify(rows));
    } else {
      response.setHeader('content-type', 'text/html; charset=utf-8').end(page);
    }
  } catch (error) {
    console.error(error);
    response.writeHead(500).end();
  }
}).listen(3000, () => console.log('http://localhost:3000'));
